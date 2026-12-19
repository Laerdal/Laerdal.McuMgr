import iOSMcuManagerLibrary
import CoreBluetooth

// @objc(IOSFirmwareInstallerX)
public class IOSFirmwareInstaller: NSObject {

    private var _manager: FirmwareUpgradeManager!
    private var _listener: IOSListenerForFirmwareInstaller!
    private var _transporter: McuMgrBleTransport!
    private var _cbPeripheral: CBPeripheral!
    private var _currentState: EIOSFirmwareInstallationState
    private var _currentBusyState: Bool = false
    private var _lastFatalErrorMessage: String = ""

    private var _lastBytesSent: Int = -1
    private var _uploadStartTimestamp: Date? = nil
    private var _lastBytesSentTimestamp: Date? = nil
    private var _packageUploadProgress = PackageUploadProgress()

    private var _preflight: Preflight? = nil // only touched on the main thread   set while the pre-flight waits for the device or while a pause holds back the upgrade it cleared

    @objc
    public init(_ cbPeripheral: CBPeripheral!, _ listener: IOSListenerForFirmwareInstaller!) {
        _listener = listener
        _cbPeripheral = cbPeripheral

        _currentState = .none
        _lastFatalErrorMessage = ""
    }

    private let EstimatedSwapTimeoutInMillisecondsWarningMinThreshold : Int16 = 1_000;

    @objc
    public func beginInstallation(
            _ imageData: Data,
            _ mode: EIOSFirmwareInstallationMode,
            _ eraseSettings: Bool,
            _ estimatedSwapTimeInMilliseconds: Int,
            _ pipelineDepth: Int,
            _ byteAlignment: Int,
            _ initialMtuSize: Int //if zero or negative then it will be set to DefaultMtuForFileUploads
    ) -> EIOSFirmwareInstallationVerdict {
        if !isCold() || isPreflightOngoing() { //if another installation is already in progress we bail out   a duplicate call during the pre-flight flips the state to error so the pre-flight is checked on its own
            onError(.installationAlreadyInProgress, "[IOSFI.BI.000] Another firmware installation is already in progress")

            return .failedInstallationAlreadyInProgress
        }

        _lastBytesSent = -1
        _uploadStartTimestamp = nil
        _lastBytesSentTimestamp = nil
        _packageUploadProgress = PackageUploadProgress()

        if (imageData.isEmpty) {
            onError(.givenFirmwareIsUnhealthy, "[IOSFI.BI.010] The firmware data-bytes given are dud")

            return .failedGivenFirmwareUnhealthy
        }

        if (pipelineDepth >= 2 && byteAlignment <= 1) {
            onError(.invalidSettings, "[IOSFI.BI.020] When pipeline-depth is set to 2 or above you must specify a byte-alignment >=2 (given byte-alignment is '\(byteAlignment)')")

            return .failedInvalidSettings
        }

        let byteAlignmentEnum = translateByteAlignmentMode(byteAlignment);
        if (byteAlignmentEnum == nil) {
            onError(.invalidSettings, "[IOSFI.BI.030] Invalid byte-alignment value '\(byteAlignment)': It must be a power of 2 up to 16")

            return .failedInvalidSettings
        }

        if (initialMtuSize > 5_000) { //negative or zero values are ok
            onError(.invalidSettings, "[IOSFI.BI.035] Invalid mtu value '\(initialMtuSize)': Must be zero or positive and less than or equal to 5_000")

            return .failedInvalidSettings
        }

        if (estimatedSwapTimeInMilliseconds >= 0 && estimatedSwapTimeInMilliseconds <= EstimatedSwapTimeoutInMillisecondsWarningMinThreshold) { //its better to just warn the calling environment instead of erroring out
            emitLogEntry(
                    "[IOSFI.BI.040] Estimated swap-time of '\(estimatedSwapTimeInMilliseconds)' milliseconds seems suspiciously low - did you mean to say '\(estimatedSwapTimeInMilliseconds * 1_000)' milliseconds instead?",
                    "firmware-installer",
                    iOSMcuManagerLibrary.McuMgrLogLevel.warning.name
            )
        }

        let imagesToInstall: ImagesToInstall
        do {
            imagesToInstall = try resolveImagesToInstall(imageData) //30
        } catch let ex {
            onError(.givenFirmwareIsUnhealthy, "[IOSFI.BI.050] The firmware given is neither a valid image nor a valid package: '\(ex.localizedDescription)'", ex)

            return .failedGivenFirmwareUnhealthy
        }

        setState(.none) //                                         order
        setBusyState(false) //                                     order
        ensureTransportIsInitializedExactlyOnce(initialMtuSize) // order
        ensureFirmwareUpgradeManagerIsInitializedExactlyOnce() //  order

        let firmwareUpgradeConfiguration = spawnFirmwareUpgradeConfiguration( //order
            mode,
            eraseSettings,
            pipelineDepth,
            byteAlignmentEnum!,
            estimatedSwapTimeInMilliseconds
        )
        if firmwareUpgradeConfiguration == nil {
            return .failedInvalidSettings //no need to log here  the spawn method takes care of logging
        }

        setState(.idle)

        let verdict: EIOSFirmwareInstallationVerdict = ThreadExecutionHelpers.EnsureExecutionOnMainUiThreadSync(work: { //10
            _packageUploadProgress = PackageUploadProgress(imageSizes: imagesToInstall.images.map { $0.data.count })

            if imagesToInstall.soleSlotLinkedImages.isEmpty {
                _manager.start(images: imagesToInstall.images, using: firmwareUpgradeConfiguration!)
            } else {
                startOnceNoImageTargetsAnActiveDirectXipSlot(imagesToInstall, firmwareUpgradeConfiguration!) //40
            }

            return .success
        })

        return verdict

        //10  starting from nordic libs version 1.10.1-alpha nordic devs enforced main-ui-thread affinity for all file-io operations upload/download/pause/cancel etc
        //    kinda sad really considering that we fought against such an approach but to no avail
        //
        //20  the hashing algorithm is very specific to nordic   there is no practical way to go about getting it other than using the McuMgrImage utility class
        //
        //30  a zip package carries one image per core (image index and slot come from its manifest) whereas a raw .bin is a single image for the application core
        //    the images are prepared on the calling thread, before the main-ui-thread closure: unzipping and hashing can take a while and a bad package is the firmware's fault not the installer's
        //
        //40  only packages that pin an image to a single slot need to ask the device first   everything else starts right away exactly as before
    }

    /// The uploader sends no target slot, so on a Direct-XIP device an image always lands in the slot that is not running. An image linked for the running slot
    /// would therefore be written to the other slot and the device could not boot it: such a package is refused before anything is uploaded unless the running
    /// slot already holds that very image (same hash), in which case the upgrade manager skips it anyway.
    /// If the device explicitly doesn't support the bootloader-mode query, or reports a mode other than Direct-XIP, the upgrade starts and the upgrade manager reports
    /// whatever goes wrong. Any other outcome (no answer, a refusal, an answer without a mode, or a Direct-XIP device that doesn't list its images or marks none of the slots of an image to install as active) fails the installation.
    private func startOnceNoImageTargetsAnActiveDirectXipSlot(_ imagesToInstall: ImagesToInstall, _ configuration: FirmwareUpgradeConfiguration) { //must run on the main thread
        let defaultManager = DefaultManager(transport: _transporter)
        let imageManager = ImageManager(transport: _transporter)
        defaultManager.logDelegate = self
        imageManager.logDelegate = self

        let preflight = Preflight(managers: [defaultManager, imageManager]) //00
        _preflight = preflight

        let failPreflight: (String, Error?) -> Void = { [weak self] message, error in
            guard let self else { return }

            self._preflight = nil
            self.onError(.firmwareExtendedDataIntegrityChecksFailed, message, error)
        }

        defaultManager.bootloaderInfo(query: .mode) { [weak self] response, error in //10
            guard let self, self._preflight === preflight else { return } //20

            guard error == nil, let response else { //50
                failPreflight("[IOSFI.SONITAADXS.003] Failed to ask the device for its bootloader mode: '\(error?.localizedDescription ?? "it gave no answer")'", error)
                return
            }

            if let refusal = response.getError() {
                if IOSFirmwareInstaller.isUnsupportedModeQueryAnswer(response) { //60
                    self.concludePreflightAndStart(preflight, imagesToInstall, configuration)
                } else {
                    failPreflight("[IOSFI.SONITAADXS.005] The device refused to tell its bootloader mode: '\(refusal.localizedDescription)'", refusal)
                }
                return
            }

            guard let mode = response.mode else {
                failPreflight("[IOSFI.SONITAADXS.007] The device answered the bootloader-mode query without a mode", nil)
                return
            }

            guard mode.isDirectXIP else {
                self.concludePreflightAndStart(preflight, imagesToInstall, configuration)
                return
            }

            imageManager.list { [weak self] response, error in //10
                guard let self, self._preflight === preflight else { return } //20

                guard error == nil, let listedImages = response?.images, !listedImages.isEmpty else { //30
                    failPreflight("[IOSFI.SONITAADXS.010] Failed to verify the slot the Direct-XIP device is running from because it didn't list its images: '\(error?.localizedDescription ?? "its answer carried no images")'", error)
                    return
                }

                let activeSlots = listedImages.filter { $0.active }
                let imageWithUnknownActiveSlot = imagesToInstall.soleSlotLinkedImages.first { image in
                    listedImages.contains { Int($0.image) == image.image } && !activeSlots.contains { Int($0.image) == image.image } //35
                }

                if let imageWithUnknownActiveSlot {
                    failPreflight("[IOSFI.SONITAADXS.012] Failed to verify the slot the Direct-XIP device is running image \(imageWithUnknownActiveSlot.image) from because it marked none of the image's slots as active", nil)
                    return
                }

                let imageForActiveSlot = imagesToInstall.soleSlotLinkedImages.first { image in
                    activeSlots.contains { Int($0.image) == image.image && Int($0.slot) == image.slot && Data($0.hash) != image.hash } //40
                }

                guard let imageForActiveSlot else {
                    self.concludePreflightAndStart(preflight, imagesToInstall, configuration)
                    return
                }

                self._preflight = nil

                let ex = ZipPackageError.imageTargetsTheActiveDirectXipSlot(image: imageForActiveSlot.image, slot: imageForActiveSlot.slot)
                self.onError(.givenFirmwareIsUnhealthy, ex.errorDescription!, ex)
            }
        }

        //00  the managers must outlive the requests they send
        //10  the library delivers every response on the main thread
        //20  a cancel() during the pre-flight wraps up the cancellation itself so the late answer of the device is ignored   so is the answer to a pre-flight
        //    that got cancelled before a new installation began
        //30  once the device is known to be Direct-XIP the upgrade must not start blind: should the upgrade manager's own listing succeed later on it would
        //    still upload an image linked for the running slot into the other one   an image index the device doesn't list at all has no running slot to clash with
        //35  a listed image index without an active slot hides the running slot just like a missing listing does   so it must not start blind either
        //40  the image is already running in that slot so the upgrade manager will not upload it
        //50  a timeout or transport error says nothing about the mode and the upgrade manager would then start without the slot check   so the pre-flight
        //    fails instead (the upgrade manager asks for the mode itself afterwards but it doesn't refuse an image linked for the running slot even if it learns of Direct-XIP)
        //60  only a device that doesn't know the query at all is taken as one without Direct-XIP reporting   that is what the upgrade manager assumes too
    }

    /// SMPv1 devices answer an unknown command with rc 'unsupported' while SMPv2 devices answer an unknown query of a known command with an OS-group error.
    /// 'queryNoValidResponse' is not among them: the device knows the query but has no value to give, which says nothing about Direct-XIP.
    private static func isUnsupportedModeQueryAnswer(_ response: BootloaderInfoResponse) -> Bool {
        if !response.rc.isSupported() {
            return true
        }

        guard let osError = response.groupRC?.groupError() as? OSManagerError else {
            return false
        }

        return osError == .queryNotRecognized
    }

    private func concludePreflightAndStart(_ preflight: Preflight, _ imagesToInstall: ImagesToInstall, _ configuration: FirmwareUpgradeConfiguration) {
        preflight.managers = []

        if preflight.isPaused { //00
            preflight.startHeldBackByPause = { [weak self] in
                self?.startOnceNoImageTargetsAnActiveDirectXipSlot(imagesToInstall, configuration)
            }
            return
        }

        _preflight = nil
        _manager.start(images: imagesToInstall.images, using: configuration)

        //00  the upgrade manager ignores a pause() before it starts so a pause requested during the pre-flight holds back the start until resume() which then
        //    repeats the pre-flight instead of reusing its verdict: a Direct-XIP device may have switched the slot it runs from in the meantime
    }

    /// A raw mcuboot .bin becomes the single application image (index 0, slot 1) and a zip package becomes every image its manifest lists.
    private func resolveImagesToInstall(_ data: Data) throws -> ImagesToInstall {
        if !isZipArchive(data) {
            return ImagesToInstall(
                    images: [
                        ImageManager.Image( //20
                                image: 0,
                                slot: 1,
                                hash: try McuMgrImage(data: data).hash,
                                data: data
                        )
                    ],
                    soleSlotLinkedImages: [] // a raw .bin says nothing about the slot it is linked for
            )
        }

        return try extractImagesOfZipPackage(data)
    }

    private func isZipArchive(_ data: Data) -> Bool {
        let zipLocalFileHeaderSignature: [UInt8] = [0x50, 0x4B, 0x03, 0x04] // "PK\u{03}\u{04}"

        return data.count >= zipLocalFileHeaderSignature.count
                && Array(data.prefix(zipLocalFileHeaderSignature.count)) == zipLocalFileHeaderSignature
    }

    private func extractImagesOfZipPackage(_ data: Data) throws -> ImagesToInstall {
        let workingFolderUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workingFolderUrl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workingFolderUrl) } // the package reads every image into memory so the folder can go right away

        let zipFileUrl = workingFolderUrl.appendingPathComponent("package.zip") // the library tells the file type apart by its extension
        try data.write(to: zipFileUrl, options: .atomic)

        let package = try McuMgrPackage(from: zipFileUrl)
        if package.images.isEmpty {
            throw McuMgrPackage.Error.manifestImageNotFound
        }

        let imagesToInstall = try package.resolveImagesSafeToInstall()

        emitLogEntry(
                "[IOSFI.EIOZP.010] the zip package carries \(imagesToInstall.images.count) image(s): \(imagesToInstall.images.map { "image \($0.image) slot \($0.slot)" }.joined(separator: ", "))",
                "firmware-installer",
                iOSMcuManagerLibrary.McuMgrLogLevel.info.name
        )

        return imagesToInstall
    }

    private func ensureFirmwareUpgradeManagerIsInitializedExactlyOnce() {
        if _manager != nil { //already initialized?
            return
        }

        _manager = FirmwareUpgradeManager(transport: _transporter, delegate: self) //00
        _manager.logDelegate = self

        //00  this doesnt throw an error   the log-delegate aspect is implemented in the extension below
    }

    private func ensureTransportIsInitializedExactlyOnce(_ initialMtuSize: Int) {
        let properMtu = initialMtuSize < 0 // -1=laerdal-mtu-default, 0=mtu-autoconfigured-by-nordic-libs, 1-and-above=user-mtu-custom-value
                ? Constants.DefaultMtuForFirmwareInstallations //00
                : initialMtuSize

        _transporter = _transporter == nil
                ? McuMgrBleTransport(_cbPeripheral)
                : _transporter

        if properMtu > 0 {
            _transporter.mtu = properMtu

            emitLogEntry("[IOSFI.ETIIEO.010] applied explicit initial-mtu-size transporter.mtu='\(String(describing: _transporter.mtu))'", McuMgrLogCategory.transport.rawValue, McuMgrLogLevel.info.name)
        } else {
            emitLogEntry("[IOSFI.ETIIEO.020] using pre-set initial-mtu-size transporter.mtu='\(String(describing: _transporter.mtu))'", McuMgrLogCategory.transport.rawValue, McuMgrLogLevel.info.name)
        }

        //00  set to DefaultMtuForFirmwareInstallations as an explicit sturdy default-mtu for the special case of ios firmware installations
        //    note that we had to resort to this because nordic 1.9.2 defaults to mtu=20(!) for some weird reason
        //    which seems to be a bug ofcourse because it causes the fw installation to fail before it even begins
    }

    private func spawnFirmwareUpgradeConfiguration(
        _ mode: EIOSFirmwareInstallationMode,
        _ eraseSettings: Bool,
        _ pipelineDepth: Int,
        _ byteAlignmentEnum: ImageUploadAlignment,
        _ estimatedSwapTimeInMilliseconds: Int
    ) -> FirmwareUpgradeConfiguration? {
        var configuration = FirmwareUpgradeConfiguration(eraseAppSettings: eraseSettings, byteAlignment: byteAlignmentEnum)

        do {
            configuration.upgradeMode = try translateFirmwareInstallationMode(mode) //0

            if (pipelineDepth > 0) { // do NOT include zero here   if the depth is set to zero then the operation will hang forever!
                configuration.pipelineDepth = pipelineDepth
            }

            if (estimatedSwapTimeInMilliseconds >= 0) {
                configuration.estimatedSwapTime = TimeInterval(estimatedSwapTimeInMilliseconds / 1_000) //1
            }

        } catch let ex {
            onError(.invalidSettings, "[IOSFI.SFUC.050] Failed to configure the firmware-installer: '\(ex.localizedDescription)")

            return nil
        }

        return configuration
        
        //1  nRF52840 requires ~10 seconds for swapping images   adjust this parameter for your device
    }

    private func isCold() -> Bool {
        return _currentState == .none
                || _currentState == .error
                || _currentState == .complete
                || _currentState == .cancelled
    }

    private func isPreflightOngoing() -> Bool {
        return ThreadExecutionHelpers.EnsureExecutionOnMainUiThreadSync(work: { _preflight != nil }) // _preflight is only touched on the main thread
    }

    private func calculateHashBytesOfData(_ data: Data) -> Data {
        var hasher = Hasher()
        hasher.combine(data)

        let hashNumeric = hasher.finalize()

        let hashData = withUnsafeBytes(of: hashNumeric.littleEndian) { Data($0) } //00

        return hashData

        //00   notice that we have to be explicit in terms of endianess to avoid nasty surprises when transmitting bytes over the air
        //     https://stackoverflow.com/a/28681106/863651
    }

    private func translateByteAlignmentMode(_ alignment: Int) -> ImageUploadAlignment? {
        if (alignment <= 0) {
            return .disabled;
        }

        switch alignment {
        case 2:
            return .twoByte
        case 4:
            return .fourByte
        case 8:
            return .eightByte
        case 16:
            return .sixteenByte
        default:
            return nil
        }
    }

    @objc
    public func getLastFatalErrorMessage() -> String {
        _lastFatalErrorMessage
    }

    @objc
    public func pause() {
        let isHeldInPreflight = ThreadExecutionHelpers.EnsureExecutionOnMainUiThreadSync(work: { () -> Bool in
            guard let preflight = _preflight else { return false }

            preflight.isPaused = true
            return true
        })

        if !isHeldInPreflight {
            _manager?.pause()
        }

        setState(.paused);
    }

    @objc
    public func resume() {
        let wasHeldInPreflight = ThreadExecutionHelpers.EnsureExecutionOnMainUiThreadSync(work: { () -> Bool in
            guard let preflight = _preflight else { return false }

            preflight.isPaused = false
            if let start = preflight.startHeldBackByPause { // the pre-flight finished while paused so it gets repeated now
                _preflight = nil
                start()
            }
            return true
        })

        if !wasHeldInPreflight {
            _manager?.resume()
        }

        setState(.uploading);
    }

    @objc
    public func cancel() {
        setState(.cancelling) //order

        if cancelPreflightIfOngoing() { //order
            return
        }

        _manager?.cancel() //order
    }

    /// The upgrade manager has not started yet while the pre-flight waits for the device (or while a pause holds back the start) so the cancellation is wrapped up here, just like the manager would.
    private func cancelPreflightIfOngoing() -> Bool {
        let wasOngoing = ThreadExecutionHelpers.EnsureExecutionOnMainUiThreadSync(work: { () -> Bool in
            if _preflight == nil {
                return false
            }

            _preflight = nil
            return true
        })

        if wasOngoing {
            upgradeDidCancel(state: .none)
        }

        return wasOngoing
    }

    @objc
    public func disconnect() {
        _transporter?.close()
    }

    private func onError(_ fatalErrorType: EIOSFirmwareInstallerFatalErrorType, _ errorMessage: String, _ error: Error? = nil) {
        let currentStateSnapshot = _currentState //00  order
        setState(.error) //                            order
        setBusyState(false) //                         order

        _lastFatalErrorMessage = errorMessage //order

        let transporterState = _transporter?.state

        Task.fireAndForgetInTheBg { [weak self] in //order   fire and forget to boost performance
            guard let self else { return }

            self.fatalErrorOccurredAdvertisement(
                    currentStateSnapshot,
                    fatalErrorType,
                    McuMgrExceptionHelpers.formatErrorMessageWithExceptionTypeAndMessage(errorMessage, error, transporterState),
                    McuMgrExceptionHelpers.deduceGlobalErrorCodeFromException(error)
            )
        }

        //00   we want to let the calling environment know in which exact state the fatal error happened in
    }

    //@objc   dont

    private func fatalErrorOccurredAdvertisement(_ currentState: EIOSFirmwareInstallationState, _ fatalErrorType: EIOSFirmwareInstallerFatalErrorType, _ errorMessage: String, _ globalErrorCode: Int) {
        _listener.fatalErrorOccurredAdvertisement(currentState, fatalErrorType, errorMessage, globalErrorCode)
    }

    //@objc   dont

    private func emitLogEntry(_ message: String, _ category: String, _ level: String) {
        Task.fireAndForgetInTheBg { [weak self] in //order   fire and forget to boost performance
            guard let self else { return }

            self._listener.logMessageAdvertisement(message, category, level)
        }
    }

    //@objc   dont

    private func cancelledAdvertisement() {
        Task.fireAndForgetInTheBg { [weak self] in //order   fire and forget to boost performance
            guard let self else { return }

            self._listener.cancelledAdvertisement()
        }
    }

    //@objc   dont

    private func busyStateChangedAdvertisement(_ busyNotIdle: Bool) {
        Task.fireAndForgetInTheBg { [weak self] in //order   fire and forget to boost performance
            guard let self else { return }

            self._listener.busyStateChangedAdvertisement(busyNotIdle)
        }
    }

    //@objc   dont

    private func stateChangedAdvertisement(
            _ oldState: EIOSFirmwareInstallationState,
            _ newState: EIOSFirmwareInstallationState
    ) {
        _listener.stateChangedAdvertisement(oldState, newState)
    }

    //@objc   dont

    private func firmwareUploadProgressPercentageAndDataThroughputChangedAdvertisement(
            _ progressPercentage: Int,
            _ averageThroughput: Float32,
            _ totalAverageThroughputInKbps: Float32
    ) {
        _listener.firmwareUploadProgressPercentageAndDataThroughputChangedAdvertisement(
                progressPercentage,
                averageThroughput,
                totalAverageThroughputInKbps
        )
    }

    private func setBusyState(_ newBusyState: Bool) {
        if (_currentBusyState == newBusyState) {
            return
        }

        Task.fireAndForgetInTheBg { [weak self] in //order   fire and forget to boost performance
            guard let self else { return }

            self.busyStateChangedAdvertisement(newBusyState)
        }
    }

    private func setState(_ newState: EIOSFirmwareInstallationState) {
        if (_currentState == newState) {
            return
        }

        let oldState = _currentState //order

        _currentState = newState //order

        Task.fireAndForgetInTheBg { [weak self] in //order   fire and forget to boost performance
            guard let self else { return }

            if (oldState == .uploading && newState == .testing) //00  order
            {
                self.firmwareUploadProgressPercentageAndDataThroughputChangedAdvertisement(100, 0, 0)
            }

            self.stateChangedAdvertisement(oldState, newState) //order
        }

        //00 trivial hotfix to deal with the fact that the file-upload progress% doesnt fill up to 100%
    }

    private func translateFirmwareInstallationMode(_ mode: EIOSFirmwareInstallationMode) throws -> FirmwareUpgradeMode {
        switch mode {

        case .testOnly: //0
            return FirmwareUpgradeMode.testOnly
        case .confirmOnly: //1
            return FirmwareUpgradeMode.confirmOnly
        case .testAndConfirm: //3
            return FirmwareUpgradeMode.testAndConfirm

        default:
            throw givenFirmwareIsUnhealthyInstallationModeError.runtimeError("Mode \(mode) is invalid")
        }
    }
}

extension IOSFirmwareInstaller: FirmwareUpgradeDelegate { //todo   calculate throughput too!

    public func upgradeDidStart(controller: FirmwareUpgradeController) {
        setState(.validating);
        setBusyState(true);
    }

    public func upgradeStateDidChange(from oldState: FirmwareUpgradeState, to newState: FirmwareUpgradeState) {
        switch newState {
        case .validate:
            setState(.validating);
        case .upload:
            setState(.uploading);
        case .test:
            setState(.testing);
        case .reset:
            setState(.resetting);
        case .confirm:
            setState(.confirming);
        case .success:
            setState(.complete);

        default:
            break // setState(.idle);  //dont
        }
    }

    public func upgradeDidComplete() {
        setState(.complete)
        setBusyState(false)
    }

    public func upgradeDidFail(inState state: FirmwareUpgradeState, with error: Error) {
        let fatalErrorType = deduceInstallationFailureType(state, error)

        onError(fatalErrorType, error.localizedDescription, error)
        setBusyState(false)
    }

    private func deduceInstallationFailureType(_ state: FirmwareUpgradeState, _ error: Error) -> EIOSFirmwareInstallerFatalErrorType {
        var fatalErrorType = EIOSFirmwareInstallerFatalErrorType.generic

        switch (state) {
        case .none: //impossible to happen   should default to .generic
            break

        case .validate:
            fatalErrorType = .firmwareExtendedDataIntegrityChecksFailed //crc checks failed before the installation even commenced
            break

        case .upload:
            fatalErrorType = .firmwareUploadingErroredOut //todo  improve this heuristic once we figure out the exact type of exception we get in case of an upload error
            break

        case .test:
            fatalErrorType = .postInstallationDeviceHealthcheckTestsFailed
            break

        case .reset:
            fatalErrorType = .postInstallationDeviceRebootingFailed
            break

        case .confirm:
            fatalErrorType = error.localizedDescription.isEmpty //todo  improve this heuristic once we figure out the exact type of exception we get in case of a swap-timeout
                    ? .firmwareFinishingImageSwapTimeout
                    : .firmwarePostInstallationConfirmationFailed
            break

        default:
            break
        }

        return fatalErrorType
    }

    public func upgradeDidCancel(state: FirmwareUpgradeState) {
        setState(.cancelled)
        setBusyState(false)
        cancelledAdvertisement()
    }

    public func uploadProgressDidChange(bytesSent: Int, imageSize: Int, timestamp: Date) {
        if (imageSize == 0) {
            return
        }

        let progress = _packageUploadProgress.absorb(bytesSent: bytesSent, imageSize: imageSize) //order   on the library's thread so the callbacks are counted in the order they arrive

        Task.fireAndForgetInTheBg { [weak self] in //order   fire and forget to boost performance
            guard let self else { return }

            let uploadProgressPercentage = (progress.bytesSent * 100) / progress.totalBytes
            let currentThroughputInKbps = self.calculateCurrentThroughputInKbps(bytesSent: progress.bytesSent, timestamp: timestamp)
            let totalAverageThroughputInKbps = self.calculateTotalAverageThroughputInKbps(bytesSent: progress.bytesSent, timestamp: timestamp)

            self.firmwareUploadProgressPercentageAndDataThroughputChangedAdvertisement(uploadProgressPercentage, currentThroughputInKbps, totalAverageThroughputInKbps)
        }
    }

    private func calculateCurrentThroughputInKbps(bytesSent: Int, timestamp: Date) -> Float32 {
        if (_lastBytesSentTimestamp == nil) {
            _lastBytesSent = bytesSent
            _lastBytesSentTimestamp = timestamp
            return 0
        }

        let intervalInSeconds = Float32(timestamp.timeIntervalSince(_lastBytesSentTimestamp!))
        if (intervalInSeconds == 0) { //almost impossible to happen but just in case
            _lastBytesSent = bytesSent
            _lastBytesSentTimestamp = timestamp
            return 0
        }

        let currentThroughputInKbps = Float32(bytesSent - _lastBytesSent) / (intervalInSeconds * 1024) //order

        _lastBytesSent = bytesSent //          order
        _lastBytesSentTimestamp = timestamp // order

        return currentThroughputInKbps
    }

    private func calculateTotalAverageThroughputInKbps(bytesSent: Int, timestamp: Date) -> Float32 {
        if (_uploadStartTimestamp == nil) {
            _uploadStartTimestamp = timestamp
            return 0
        }

        let secondsSinceUploadStart = Float32(timestamp.timeIntervalSince(_uploadStartTimestamp!))
        if (secondsSinceUploadStart == 0) { //should be impossible but just in case
            return 0
        }

        return Float32(bytesSent) / (secondsSinceUploadStart * 1024)
    }
}

extension IOSFirmwareInstaller: McuMgrLogDelegate {
    public func log(
            _ msg: String,
            ofCategory category: iOSMcuManagerLibrary.McuMgrLogCategory,
            atLevel level: iOSMcuManagerLibrary.McuMgrLogLevel
    ) {
        emitLogEntry(
                msg,
                category.rawValue,
                level.name
        )
    }
}

/// The library reports upload progress one image at a time and starts the next image again from zero.
/// This keeps the running total of a whole package, so the percentage and the throughput never go backwards.
/// An image the device already holds is not uploaded, so the total then stays above what is sent and the bar stops short of 100% (the library says nothing about which images it skips).
struct PackageUploadProgress {
    private let _imageSizes: [Int]
    private let _totalBytes: Int
    private var _bytesOfFinishedImages = 0
    private var _sizeOfCurrentImage = 0
    private var _currentImageIsFinished = false

    init(imageSizes: [Int] = []) {
        _imageSizes = imageSizes
        _totalBytes = imageSizes.reduce(0, +)
    }

    mutating func absorb(bytesSent: Int, imageSize: Int) -> (bytesSent: Int, totalBytes: Int) {
        if !_imageSizes.contains(imageSize) { // the library reports 100 of 100 when there is nothing to upload
            return (bytesSent, imageSize)
        }

        if _currentImageIsFinished && bytesSent < imageSize { // the next image began
            _bytesOfFinishedImages += _sizeOfCurrentImage
        }

        _sizeOfCurrentImage = imageSize
        _currentImageIsFinished = bytesSent >= imageSize

        return (_bytesOfFinishedImages + bytesSent, _totalBytes)
    }
}

/// One pre-flight of IOSFirmwareInstaller: compared by identity so the late answers to a cancelled pre-flight never touch the one of a newer installation.
private final class Preflight {
    var managers: [McuManager]
    var isPaused = false
    var startHeldBackByPause: (() -> Void)? = nil

    init(managers: [McuManager]) {
        self.managers = managers
    }
}

enum ZipPackageError: Error, LocalizedError {
    case imageDoesNotMatchItsManifestEntry(file: String, expectedBytes: Int, foundBytes: Int)
    case imagesShareTheSameTarget(image: Int, slot: Int)
    case suitPackagesAreNotSupported
    case imagesShareTheSameHash(image: Int, otherImage: Int)
    case imageIndexIsNegative(image: Int)
    case imageTargetsTheActiveDirectXipSlot(image: Int, slot: Int)
    case slotIsNegative(file: String, slot: Int)

    var errorDescription: String? {
        switch self {
        case .imageDoesNotMatchItsManifestEntry(let file, let expectedBytes, let foundBytes):
            return "[IOSFI.EIOZP.020] the manifest says '\(file)' has \(expectedBytes) bytes but the image read for it has \(foundBytes)"
        case .imagesShareTheSameTarget(let image, let slot):
            return "[IOSFI.EIOZP.030] more than one image of the package targets image \(image) slot \(slot)"
        case .suitPackagesAreNotSupported:
            return "[IOSFI.EIOZP.040] SUIT packages are not supported: the installation lacks the upload-only mode, the settings-erasure restriction and the resource handling they need"
        case .imagesShareTheSameHash(let image, let otherImage):
            return "[IOSFI.EIOZP.050] the images for image \(image) and image \(otherImage) have the same hash: the upgrade manager tracks images by hash and could not tell them apart"
        case .imageIndexIsNegative(let image):
            return "[IOSFI.EIOZP.060] image index \(image) is negative: the uploader treats every index at or below zero as image 0"
        case .imageTargetsTheActiveDirectXipSlot(let image, let slot):
            return "[IOSFI.EIOZP.070] the only image of the package for image \(image) is linked for slot \(slot) which is the slot the device is running from: the uploader would write it to the other slot where it cannot boot"
        case .slotIsNegative(let file, let slot):
            return "[IOSFI.EIOZP.080] the manifest links '\(file)' for slot \(slot): a slot cannot be negative"
        }
    }
}

/// The images to hand over to the upgrade manager, plus those of them which the device must be asked about first (see startOnceNoImageTargetsAnActiveDirectXipSlot()).
struct ImagesToInstall {
    let images: [ImageManager.Image]
    let soleSlotLinkedImages: [ImageManager.Image] // the manifest pins each of them to a slot and the package has no other image for its image index

    init(images: [ImageManager.Image], soleSlotLinkedImages: [ImageManager.Image]) {
        self.images = images
        self.soleSlotLinkedImages = soleSlotLinkedImages
    }
}

extension McuMgrPackage {
    /// Refuses the packages the upgrade manager would install wrongly and returns the images to install.
    /// The upgrade manager tracks images by hash only, the uploader sends no image field for an index at or below zero, and SUIT packages need a configuration the installer does not set up.
    /// The size of each image is checked against its manifest entry and no two images may target the same image and slot, as a last line of defence against a package the library misread.
    func resolveImagesSafeToInstall() throws -> ImagesToInstall {
        if isForSUIT { //the upload would go ahead without the upload-only mode and the settings-erasure restriction a suit package needs
            throw ZipPackageError.suitPackagesAreNotSupported
        }

        for image in images where image.image < 0 {
            throw ZipPackageError.imageIndexIsNegative(image: image.image)
        }

        for file in manifest?.files ?? [] { //checked on the manifest because the library keeps only slot % 2 of it: -1 would match neither slot and -2 would silently become slot 0
            if let declaredSlot = file.declaredSlot, declaredSlot < 0 {
                throw ZipPackageError.slotIsNegative(file: file.file, slot: declaredSlot)
            }
        }

        var firstImageOfHash = [Data: Int]()
        for image in images {
            if let otherImage = firstImageOfHash[image.hash] {
                throw ZipPackageError.imagesShareTheSameHash(image: image.image, otherImage: otherImage)
            }

            firstImageOfHash[image.hash] = image.image
        }

        guard let files = manifest?.files, files.count == images.count else {
            return ImagesToInstall(images: images, soleSlotLinkedImages: [])
        }

        for (file, image) in zip(files, images) where file.size != image.data.count {
            throw ZipPackageError.imageDoesNotMatchItsManifestEntry(file: file.file, expectedBytes: file.size, foundBytes: image.data.count)
        }

        let targetedImages = givingSlotsToSlotlessMcubootEntries(of: files)

        var targets = Set<String>()
        for image in targetedImages where !targets.insert("\(image.image)/\(image.slot)").inserted {
            throw ZipPackageError.imagesShareTheSameTarget(image: image.image, slot: image.slot)
        }

        let imageCountOfIndex = Dictionary(grouping: targetedImages, by: { $0.image }).mapValues { $0.count }
        let soleSlotLinkedImages = zip(files, targetedImages)
                .filter { file, image in file.declaredSlot != nil && imageCountOfIndex[image.image] == 1 }
                .map { _, image in image }

        return ImagesToInstall(images: targetedImages, soleSlotLinkedImages: soleSlotLinkedImages)
    }

    /// Packages from before nRF Connect SDK 3.0 list the two Direct-XIP variants of an image as "mcuboot" entries without a slot, and the library defaults both to slot 1.
    /// Like Android (ZipPackage.java) such a pair gets slots 0 and 1 in manifest order. A lone slotless entry keeps the default slot of the library, and so do three or more
    /// of them (the upgrade manager only picks between two variants) which the duplicate-target check then refuses.
    private func givingSlotsToSlotlessMcubootEntries(of files: [McuMgrManifest.File]) -> [ImageManager.Image] {
        let slotlessMcubootEntries = files.indices.filter { files[$0].content == .mcuboot && files[$0].declaredSlot == nil }
        let slotlessMcubootEntriesOfIndex = Dictionary(grouping: slotlessMcubootEntries, by: { images[$0].image })

        var targetedImages = images
        for entries in slotlessMcubootEntriesOfIndex.values where entries.count == 2 {
            for (slot, entry) in entries.enumerated() {
                let image = images[entry]
                targetedImages[entry] = ImageManager.Image(name: image.name, image: image.image, slot: slot, content: image.content, hash: image.hash, data: image.data)
            }
        }

        return targetedImages
    }
}
