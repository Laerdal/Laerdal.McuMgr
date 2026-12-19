package no.laerdal.mcumgr_laerdal_wrapper;

import android.bluetooth.BluetoothDevice;
import android.content.Context;
import androidx.annotation.NonNull;
import no.nordicsemi.android.mcumgr.McuMgrCallback;
import no.nordicsemi.android.mcumgr.McuMgrErrorCode;
import no.nordicsemi.android.mcumgr.McuMgrTransport;
import no.nordicsemi.android.mcumgr.ble.McuMgrBleTransport;
import no.nordicsemi.android.mcumgr.exception.McuMgrException;
import no.nordicsemi.android.mcumgr.managers.ImageManager;
import no.nordicsemi.android.mcumgr.response.HasReturnCode;
import no.nordicsemi.android.mcumgr.response.img.McuMgrImageResponse;
import no.nordicsemi.android.mcumgr.response.img.McuMgrImageStateResponse;
import org.jetbrains.annotations.Contract;

@SuppressWarnings("unused")
public class AndroidFirmwareEraser
{

    private ImageManager _imageManager;
    private final McuMgrBleTransport _transport;

    /**
     * Constructs a firmware installer for a specific android-context and bluetooth-device.
     *
     * @param context         the android-context of the calling environment
     * @param bluetoothDevice the device to perform the firmware-install on
     */
    public AndroidFirmwareEraser(@NonNull final Context context, @NonNull final BluetoothDevice bluetoothDevice)
    {
        _transport = new McuMgrBleTransport(context, bluetoothDevice);
    }

    public EAndroidFirmwareEraserInitializationVerdict beginErasure(final int imageIndex)
    {
        if (!IsCold())
        { //keep first
            onError("[AFE.BE.000] Another reset operation is already in progress (state='" + _currentState + "')");

            return EAndroidFirmwareEraserInitializationVerdict.FAILED__OTHER_ERASURE_ALREADY_IN_PROGRESS;
        }

        try
        {
            setState(EAndroidFirmwareEraserState.IDLE); //order
            _imageManager = new ImageManager(_transport); //order
            busyStateChangedAdvertisement(true); //order
            setState(EAndroidFirmwareEraserState.ERASING); //order

            AndroidFirmwareEraser self = this;
            _imageManager.erase(imageIndex, new McuMgrCallback<McuMgrImageResponse>()
            {
                @Override
                public void onResponse(@NonNull final McuMgrImageResponse response)
                {
                    if (!response.isSuccess())
                    { // check for an error return code
                        self.onError("[AFE.BE.010] Erasure failed (error-code '" + response.getReturnCode().toString() + "')", response.getReturnCode(), response.getGroupReturnCode());
                        return;
                    }

                    readImageErasure();
                    setState(EAndroidFirmwareEraserState.COMPLETE);
                }

                @Override
                public void onError(@NonNull final McuMgrException exception)
                {
                    self.onError("[AFE.BE.020] Erasure failed '" + exception.getMessage() + "'", exception);

                    busyStateChangedAdvertisement(false);
                }
            });
        }
        catch (final Exception ex)
        {
            onError("[AFE.BE.010] Failed to initialize erase operation: '" + ex.getMessage() + "'", ex);
            return EAndroidFirmwareEraserInitializationVerdict.FAILED__ERROR_UPON_COMMENCING;
        }

        return EAndroidFirmwareEraserInitializationVerdict.SUCCESS;
    }

    public void disconnect()
    {
        if (_imageManager == null)
            return;

        final McuMgrTransport mcuMgrTransporter = _imageManager.getTransporter();
        if (!(mcuMgrTransporter instanceof McuMgrBleTransport))
            return;

        mcuMgrTransporter.release();
    }

    @Contract(pure = true)
    private boolean IsCold()
    {
        return _currentState == EAndroidFirmwareEraserState.NONE
                || _currentState == EAndroidFirmwareEraserState.COMPLETE;
    }

    private EAndroidFirmwareEraserState _currentState = EAndroidFirmwareEraserState.NONE;

    private void setState(EAndroidFirmwareEraserState newState)
    {
        final EAndroidFirmwareEraserState oldState = _currentState; //order

        _currentState = newState; //order

        stateChangedAdvertisement(oldState, newState); //order
    }

    @Contract(pure = true)
    public void stateChangedAdvertisement(EAndroidFirmwareEraserState oldState, EAndroidFirmwareEraserState currentState)
    {
        //this method is intentionally empty   its meant to be overridden by csharp binding libraries to intercept updates
    }

    private String _lastFatalErrorMessage;

    @Contract(pure = true)
    public String getLastFatalErrorMessage()
    {
        return _lastFatalErrorMessage;
    }

    private void onError(final String errorMessage)
    {
        onError(errorMessage, null);
    }

    private void onError(final String errorMessage, final Exception exception)
    {
        //noinspection ConstantValue
        boolean isConnectedNow = _transport != null && _transport.isConnected();

        onErrorImpl(
                McuMgrExceptionHelpers.FormatErrorMessageWithExceptionTypeAndMessage(errorMessage, exception),
                McuMgrExceptionHelpers.DeduceGlobalErrorCodeFromException(exception, isConnectedNow)
        );
    }

    private void onError(final String errorMessage, final McuMgrErrorCode exceptionCodeSpecs, final HasReturnCode.GroupReturnCode groupReturnCodeSpecs)
    {
        onErrorImpl(
                McuMgrExceptionHelpers.FormatErrorMessageWithErrorCodes(errorMessage, exceptionCodeSpecs, groupReturnCodeSpecs),
                McuMgrExceptionHelpers.DeduceGlobalErrorCodeFromException(groupReturnCodeSpecs, exceptionCodeSpecs)
        );
    }

    private void onErrorImpl(final String errorMessage, final int globalErrorCode)
    {
        setState(EAndroidFirmwareEraserState.FAILED);

        fatalErrorOccurredAdvertisement(errorMessage, globalErrorCode);
    }

    public void fatalErrorOccurredAdvertisement(final String errorMessage, int globalErrorCode)
    {
        _lastFatalErrorMessage = errorMessage; //this method is meant to be overridden by csharp binding libraries to intercept updates
    }

    @Contract(pure = true)
    public void logMessageAdvertisement(final String message, final String category, final String level)
    {
        //this method is intentionally empty   its meant to be overridden by csharp binding libraries to intercept updates
    }

    @Contract(pure = true)
    public void busyStateChangedAdvertisement(final boolean busyNotIdle)
    {
        //this method is intentionally empty   its meant to be overridden by csharp binding libraries to intercept updates
    }

    private void readImageErasure()
    {
        busyStateChangedAdvertisement(true);

        AndroidFirmwareEraser self = this;

        _imageManager.list(new McuMgrCallback<McuMgrImageStateResponse>()
        {
            @Override
            public void onResponse(@NonNull final McuMgrImageStateResponse response)
            {
                // postReady(response);
                busyStateChangedAdvertisement(false);
            }

            @Override
            public void onError(@NonNull final McuMgrException exception)
            {
                self.onError("[AFE.RIE.OE.010] Failed to read firmware images after firmware erasure : " + exception.getMessage(), exception);
                busyStateChangedAdvertisement(false);
            }
        });
    }

}
