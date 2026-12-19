package no.laerdal.mcumgr_laerdal_wrapper;

import android.util.Pair;
import androidx.annotation.NonNull;
import no.nordicsemi.android.mcumgr.dfu.mcuboot.model.TargetImage;
import no.nordicsemi.android.mcumgr.exception.McuMgrException;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.*;
import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

public final class ZipPackage {
    private static final String MANIFEST = "manifest.json";

    // parsed by hand with the android-builtin org.json so that the wrapper doesnt drag along any json-library that the nuget would have to embed
    private static class Manifest {
        private final List<File> files = new ArrayList<>(2);

        private static class File {
            private String type; // "application", "mcuboot", ...
            private String file;
            private int imageIndex; // 0 = not specified in the manifest
            private int slot = -1; // -1 = not specified in the manifest (NCS specifies it for every image of a direct-XIP package)

            File() { // non-private on purpose   a private ctor would make javac emit a synthetic ZipPackage$1 accessor-class
            }
        }

        @NonNull
        static Manifest parse(@NonNull final byte[] rawJson) throws IOException {
            try {
                final JSONArray filesJson = new JSONObject(new String(rawJson, StandardCharsets.UTF_8)).optJSONArray("files");
                if (filesJson == null)
                    throw new IOException("Manifest '" + MANIFEST + "' doesn't contain a 'files' array");

                final Manifest manifest = new Manifest();
                for (int i = 0; i < filesJson.length(); i++) {
                    final JSONObject fileJson = filesJson.getJSONObject(i);

                    final File fileSpecs = new File();
                    fileSpecs.type = fileJson.isNull("type") ? null : fileJson.optString("type");
                    fileSpecs.file = fileJson.isNull("file") ? null : fileJson.optString("file");
                    fileSpecs.imageIndex = readIntIfPresent(fileJson, "image_index", 0);
                    fileSpecs.slot = readIntIfPresent(fileJson, "slot", -1);
                    if (!fileJson.isNull("slot") && fileSpecs.slot < 0) // an explicit negative slot is an error rather than a request for the default slot
                        throw new IOException("Manifest '" + MANIFEST + "' links '" + fileSpecs.file + "' for slot " + fileSpecs.slot + ": a slot cannot be negative");

                    manifest.files.add(fileSpecs);
                }

                return manifest;
            } catch (final JSONException ex) {
                throw new IOException("Manifest '" + MANIFEST + "' is not valid json", ex);
            }
        }

        // a missing or null field falls back to its default but a value that is not an exact 32-bit integer (be it a number or a numeric string) is
        // rejected   optInt() would instead silently truncate 0.5 to 0 and turn "bad" into the default which could send an image to the wrong target
        private static int readIntIfPresent(@NonNull final JSONObject json, @NonNull final String key, final int defaultValue) throws IOException {
            if (json.isNull(key))
                return defaultValue;

            final Object rawValue = json.opt(key);
            if (!(rawValue instanceof Number) && !(rawValue instanceof String))
                throw new IOException("Manifest '" + MANIFEST + "' has a non-numeric '" + key + "': " + rawValue);

            try {
                return new BigDecimal(rawValue.toString().trim()).intValueExact();
            } catch (final NumberFormatException | ArithmeticException ex) {
                throw new IOException("Manifest '" + MANIFEST + "' has a '" + key + "' that is not a 32-bit integer: " + rawValue, ex);
            }
        }
    }

    private Manifest manifest;
    private final List<Pair<Integer, byte[]>> binaries;
    private final List<Integer> slots = new ArrayList<>(2); // the target slot of each entry in 'binaries'

    public ZipPackage(@NonNull final byte[] data) throws IOException {
        final ZipInputStream zis = new ZipInputStream( // Unzip the file and look for the manifest.json
                new ByteArrayInputStream(data)
        );

        ZipEntry ze;
        Map<String, byte[]> entries = new HashMap<>();
        while ((ze = zis.getNextEntry()) != null) {

            if (ze.isDirectory())
                throw new IOException("Invalid ZIP");

            final String name = validateFilename(ze.getName(), ".");

            if (name.equals(MANIFEST)) {
                manifest = Manifest.parse(getData(zis));

            } else if (name.endsWith(".bin")) {
                final byte[] content = getData(zis);
                entries.put(name, content);
            }

        }

        binaries = new ArrayList<>(2);
        if (manifest == null) {
            // throw new IOException("Zip package doesn't contain a manifest file named '" + MANIFEST + "'!"); //nah   lets be a bit practical

            int i = 0;
            for (Map.Entry<String, byte[]> entry : entries.entrySet()) {
                binaries.add(new Pair<>(i++, entry.getValue()));
                slots.add(TargetImage.SLOT_SECONDARY);
            }

        } else {
            int mcubootSlot = 0;
            for (final Manifest.File fileSpecs : manifest.files) { // Search for images
                final byte[] rawBytes = entries.get(fileSpecs.file);
                if (rawBytes == null)
                    throw new IOException("File not found: " + fileSpecs.file);

                binaries.add(new Pair<>(fileSpecs.imageIndex, rawBytes));

                // Same defaults as in the ZipPackage of nRF Connect Device Manager: images without a slot go to the secondary slot,
                // except for "mcuboot" images whose slot (before NCS 3.0) is given by their order of appearance in the manifest
                if (fileSpecs.slot >= 0) {
                    slots.add(fileSpecs.slot);
                } else if ("mcuboot".equals(fileSpecs.type)) {
                    slots.add(mcubootSlot++);
                } else {
                    slots.add(TargetImage.SLOT_SECONDARY);
                }
            }
        }

    }

    public List<Pair<Integer, byte[]>> getBinaries() {
        return binaries;
    }

    /**
     * Same images as {@link #getBinaries()} but each one also carries its target slot from the manifest.
     * This is vital for MCUboot direct-XIP packages which contain one image per slot.
     */
    List<TargetImage> getTargetImages() throws McuMgrException {
        final List<TargetImage> targetImages = new ArrayList<>(binaries.size());
        for (int i = 0; i < binaries.size(); i++) {
            targetImages.add(new TargetImage(binaries.get(i).first, slots.get(i), binaries.get(i).second));
        }
        return targetImages;
    }

    private byte[] getData(@NonNull ZipInputStream zis) throws IOException {
        final byte[] buffer = new byte[1024];

        // Read file content to byte array
        final ByteArrayOutputStream os = new ByteArrayOutputStream();
        int count;
        while ((count = zis.read(buffer)) != -1) {
            os.write(buffer, 0, count);
        }
        return os.toByteArray();
    }

    /**
     * Validates the path (not the content) of the zip file to prevent path traversal issues.
     *
     * <p> When unzipping an archive, always validate the compressed files' paths and reject any path
     * that has a path traversal (such as ../..). Simply looking for .. characters in the compressed
     * file's path may not be enough to prevent path traversal issues. The code validates the name of
     * the entry before extracting the entry. If the name is invalid, the entire extraction is aborted.
     * <p>
     *
     * @param filename    The path to the file.
     * @param intendedDir The intended directory where the zip should be.
     * @return The validated path to the file.
     * @throws java.io.IOException Thrown in case of path traversal issues.
     */
    @SuppressWarnings("SameParameterValue")
    private String validateFilename(@NonNull final String filename, @NonNull final String intendedDir) throws IOException {
        File f = new File(filename);
        String canonicalPath = f.getCanonicalPath();

        File iD = new File(intendedDir);
        String canonicalID = iD.getCanonicalPath();

        if (canonicalPath.startsWith(canonicalID)) {
            return canonicalPath.substring(1); // remove leading "/"
        } else {
            throw new IllegalStateException("File is outside extraction target directory.");
        }
    }

}
