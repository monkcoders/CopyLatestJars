import java.io.*;
import java.nio.file.*;
import java.text.SimpleDateFormat;
import java.util.*;
import java.util.jar.*;
import java.util.regex.*;

/**
 * JarCopyManager - Copies JAR files from multiple source folders to a destination,
 * handling duplicates and version conflicts with configurable resolution strategy.
 *
 * <p>Features:
 * <ul>
 *   <li>Parses artifact name, version, and classifier from JAR filenames</li>
 *   <li>Supports Maven, OSGi, underscore-separated, and classifier-based naming</li>
 *   <li>Handles SNAPSHOT, RC, Alpha, Beta, Final, GA, RELEASE, milestone qualifiers</li>
 *   <li>Browser download duplicate detection (e.g., "file (1).jar")</li>
 *   <li>Numeric segment-by-segment version comparison</li>
 *   <li>MANIFEST.MF/pom.properties validation for version‐conflict groups</li>
 *   <li>Interactive version conflict resolution (Latest / Oldest / Ask each)</li>
 *   <li>Timestamped CSV report of all actions</li>
 * </ul>
 *
 * <p>Usage:
 * <pre>
 *   java JarCopyManager [--sources dir1,dir2,...] [--dest dir]
 *   java JarCopyManager                                         (uses hardcoded defaults)
 * </pre>
 *
 * <p>Java 8 compatible. No external dependencies.
 */
public class JarCopyManager {

    // ═══════════════════════════════════════════════════════════════════════════
    //  Configuration — Change these defaults as needed
    // ═══════════════════════════════════════════════════════════════════════════

    private static final String[] DEFAULT_SOURCES = {
        "inputJars/input1",
        "inputJars/input2",
        "inputJars/input3"
    };
    private static final String DEFAULT_DEST = "outputJars/output1";

    // ═══════════════════════════════════════════════════════════════════════════
    //  Enums
    // ═══════════════════════════════════════════════════════════════════════════

    /** Status recorded for each JAR in the CSV report. */
    enum Status {
        COPIED,
        SKIPPED_DUPLICATE,
        SKIPPED_VERSION,
        ERROR
    }

    /** Version‐conflict resolution strategy. */
    enum Strategy {
        LATEST,
        OLDEST,
        ASK_EACH
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  JarInfo — Represents a parsed JAR file
    // ═══════════════════════════════════════════════════════════════════════════

    static class JarInfo {
        final String artifactName;        // e.g. "commons-lang3"
        final String version;             // e.g. "3.12.0" or "" if versionless
        final String classifier;          // e.g. "jre", "sources", or ""
        final String fullFileName;        // original filename on disk
        final String cleanFileName;       // cleaned (browser‐dup suffix removed)
        final File   sourcePath;          // full path to the JAR
        final String sourceDir;           // source directory path
        final int    folderIndex;         // priority (lower = higher priority)
        final boolean isBrowserDuplicate; // true if " (N)" suffix was stripped

        JarInfo(String artifactName, String version, String classifier,
                String fullFileName, String cleanFileName, File sourcePath,
                String sourceDir, int folderIndex, boolean isBrowserDuplicate) {
            this.artifactName      = artifactName;
            this.version           = version;
            this.classifier        = classifier;
            this.fullFileName      = fullFileName;
            this.cleanFileName     = cleanFileName;
            this.sourcePath        = sourcePath;
            this.sourceDir         = sourceDir;
            this.folderIndex       = folderIndex;
            this.isBrowserDuplicate = isBrowserDuplicate;
        }

        /** Grouping key = artifactName  or  artifactName|classifier */
        String getGroupKey() {
            return classifier.isEmpty() ? artifactName : artifactName + "|" + classifier;
        }

        /** Human‐readable version label. */
        String getDisplayVersion() {
            return version.isEmpty() ? "(no version)" : "v" + version;
        }

        @Override
        public String toString() {
            return cleanFileName + " [" + getDisplayVersion() + " from " + sourceDir + "]";
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  JarParser — Parses JAR filenames into JarInfo objects
    // ═══════════════════════════════════════════════════════════════════════════

    static class JarParser {

        /**
         * Multi‐segment version start: digit followed by (dot + word‐chars) one or more times.
         * Matches: 3.12.0, 4.1.86.Final, 2.8.0.v20130125
         */
        private static final Pattern VERSION_MULTI_SEGMENT =
                Pattern.compile("^\\d+(\\.\\w+)+");

        /**
         * Date‐based version: 4+ digits, optionally dot‐separated sub‐parts.
         * Matches: 20260311, 20260311.120000
         */
        private static final Pattern DATE_VERSION =
                Pattern.compile("^\\d{4,}(\\.\\d+)*$");

        /** Browser duplicate suffix: " (1)", " (2)", etc. at end of base name. */
        private static final Pattern BROWSER_DUP_SUFFIX =
                Pattern.compile("\\s*\\(\\d+\\)$");

        /**
         * Known version qualifier tokens (case‐insensitive).
         * These appear after the version core separated by '-' and are still part
         * of the version, NOT classifiers.
         */
        private static final Pattern VERSION_QUALIFIER = Pattern.compile(
                "(?i)^(SNAPSHOT|RC\\d*|CR\\d*|M\\d+|Alpha\\d*|Beta\\d*|Final|" +
                "RELEASE|GA|SP\\d+|incubating|build\\d*|r\\d+|v\\d[\\w.]*)$"
        );

        /** Pure numeric token (build numbers like 0546, 1). */
        private static final Pattern PURE_NUMERIC = Pattern.compile("^\\d+$");

        /** Date‐like token in version: 20260311, 20260311.120000 */
        private static final Pattern DATE_TOKEN =
                Pattern.compile("^\\d{8,}(\\.\\d+)?$");

        /**
         * Parses a JAR file into a JarInfo object.
         *
         * <p>Algorithm:
         * <ol>
         *   <li>Strip .jar extension</li>
         *   <li>Strip browser‐duplicate suffix (" (N)")</li>
         *   <li>Try hyphen‐separated parsing, then underscore‐separated</li>
         *   <li>Find the first token that looks like a version start</li>
         *   <li>Separate version qualifiers from classifiers</li>
         * </ol>
         */
        static JarInfo parse(File jarFile, String sourceDir, int folderIndex) {
            String filename = jarFile.getName();

            if (!filename.toLowerCase().endsWith(".jar")) {
                return null;
            }

            // Strip .jar extension
            String baseName = filename.substring(0, filename.length() - 4);

            // Detect and strip browser duplicate suffix
            boolean isBrowserDup = BROWSER_DUP_SUFFIX.matcher(baseName).find();
            String cleanBase = BROWSER_DUP_SUFFIX.matcher(baseName).replaceAll("");
            String cleanFileName = cleanBase + ".jar";

            // Try hyphen‐separated parsing first, then underscore
            String[] parsed = tryParseSeparator(cleanBase, "-");
            if (parsed == null) {
                parsed = tryParseSeparator(cleanBase, "_");
            }

            String artifactName, version, classifier;
            if (parsed != null) {
                artifactName = parsed[0];
                version      = parsed[1];
                classifier   = parsed[2];
            } else {
                // Versionless JAR
                artifactName = cleanBase;
                version      = "";
                classifier   = "";
            }

            return new JarInfo(artifactName, version, classifier,
                    filename, cleanFileName, jarFile, sourceDir,
                    folderIndex, isBrowserDup);
        }

        /**
         * Tries to split baseName into [artifactName, version, classifier]
         * using the given separator character.
         *
         * @return String[3] or null if no version token found
         */
        private static String[] tryParseSeparator(String baseName, String separator) {
            String[] tokens = baseName.split(Pattern.quote(separator));

            if (tokens.length < 2) {
                return null;
            }

            // Find the first token (index >= 1) that looks like a version start
            int versionIndex = -1;
            for (int i = 1; i < tokens.length; i++) {
                if (isVersionStart(tokens[i])) {
                    versionIndex = i;
                    break;
                }
            }

            if (versionIndex < 0) {
                return null;
            }

            // Artifact name = tokens[0..versionIndex-1] joined by the separator
            StringBuilder nameBuilder = new StringBuilder();
            for (int i = 0; i < versionIndex; i++) {
                if (i > 0) nameBuilder.append(separator);
                nameBuilder.append(tokens[i]);
            }
            String artifactName = nameBuilder.toString();

            // Extract versionAndRest from the original string to preserve internal hyphens
            int splitPos = 0;
            for (int i = 0; i < versionIndex; i++) {
                splitPos += tokens[i].length() + separator.length();
            }
            String versionAndRest = baseName.substring(splitPos);

            // Split versionAndRest by "-" to separate version core + qualifiers from classifier
            String[] vTokens = versionAndRest.split("-");

            StringBuilder versionBuilder = new StringBuilder(vTokens[0]); // version core
            String classifier = "";

            for (int i = 1; i < vTokens.length; i++) {
                if (isVersionQualifier(vTokens[i])) {
                    versionBuilder.append("-").append(vTokens[i]);
                } else {
                    // Everything from here onward is the classifier
                    StringBuilder classifierBuilder = new StringBuilder(vTokens[i]);
                    for (int j = i + 1; j < vTokens.length; j++) {
                        classifierBuilder.append("-").append(vTokens[j]);
                    }
                    classifier = classifierBuilder.toString();
                    break;
                }
            }

            return new String[]{ artifactName, versionBuilder.toString(), classifier };
        }

        /** Does the token look like the start of a version string? */
        private static boolean isVersionStart(String token) {
            // Multi‐segment: 3.12.0, 4.1.86.Final, 2.8.0.v20130125
            if (VERSION_MULTI_SEGMENT.matcher(token).find()) {
                return true;
            }
            // Date‐based: 20260311, 20260311.120000
            return DATE_VERSION.matcher(token).matches();
        }

        /** Is this hyphen‐delimited token a version qualifier (not a classifier)? */
        private static boolean isVersionQualifier(String token) {
            return VERSION_QUALIFIER.matcher(token).matches()
                || PURE_NUMERIC.matcher(token).matches()
                || DATE_TOKEN.matcher(token).matches();
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  VersionComparator — Segment‐by‐segment numeric version comparison
    // ═══════════════════════════════════════════════════════════════════════════

    static class VersionComparator implements Comparator<String> {

        static final VersionComparator INSTANCE = new VersionComparator();

        /**
         * Qualifier ranking (higher number = newer / more stable).
         * Pre‐release qualifiers have negative ranks.
         */
        private static final Map<String, Integer> QUALIFIER_RANKS;
        static {
            Map<String, Integer> ranks = new HashMap<String, Integer>();
            ranks.put("alpha",     -50);
            ranks.put("a",         -50);
            ranks.put("beta",      -40);
            ranks.put("b",         -40);
            ranks.put("milestone", -30);
            ranks.put("m",         -30);
            ranks.put("cr",        -20);
            ranks.put("rc",        -20);
            ranks.put("snapshot",  -10);
            ranks.put("",            0);   // release (no qualifier)
            ranks.put("final",       0);
            ranks.put("ga",          0);
            ranks.put("release",     0);
            ranks.put("sp",         10);   // service pack
            QUALIFIER_RANKS = Collections.unmodifiableMap(ranks);
        }

        @Override
        public int compare(String v1, String v2) {
            if (v1 == null && v2 == null) return 0;
            if (v1 == null) return -1;
            if (v2 == null) return  1;
            if (v1.equals(v2))  return 0;

            String[] seg1 = splitVersion(v1);
            String[] seg2 = splitVersion(v2);
            int maxLen = Math.max(seg1.length, seg2.length);

            for (int i = 0; i < maxLen; i++) {
                String s1 = i < seg1.length ? seg1[i] : null;
                String s2 = i < seg2.length ? seg2[i] : null;
                int cmp = compareSegments(s1, s2);
                if (cmp != 0) return cmp;
            }
            return 0;
        }

        /** Splits a version string into segments on '.', '-', and '+'. */
        private String[] splitVersion(String version) {
            if (version == null || version.isEmpty()) return new String[0];
            return version.split("[.\\-+]");
        }

        /**
         * Compares two individual version segments.
         * Rules:
         * <ul>
         *   <li>Both numeric → integer comparison</li>
         *   <li>Both qualifiers → rank comparison, tie‐broken by trailing number</li>
         *   <li>One numeric, one qualifier → numeric wins</li>
         *   <li>Missing segment → treated as "release" (rank 0) for qualifiers
         *       or 0 for numeric context</li>
         * </ul>
         */
        private int compareSegments(String s1, String s2) {
            if (s1 == null && s2 == null) return 0;

            boolean s1Num = s1 != null && isNumeric(s1);
            boolean s2Num = s2 != null && isNumeric(s2);

            // Handle missing (null) segments
            if (s1 == null) {
                // e.g. comparing "1.0" vs "1.0.1" or "1.0" vs "1.0-SNAPSHOT"
                if (s2Num) return -1;              // missing < numeric (1.0 < 1.0.1)
                int rank2 = getQualifierRank(s2);
                if (rank2 < 0) return 1;           // missing > pre‐release (1.0 > 1.0-SNAPSHOT)
                return -1;                         // missing < post‐release or build qualifier
            }
            if (s2 == null) {
                if (s1Num) return 1;
                int rank1 = getQualifierRank(s1);
                if (rank1 < 0) return -1;
                return 1;
            }

            // Both numeric → compare as long
            if (s1Num && s2Num) {
                return Long.compare(Long.parseLong(s1), Long.parseLong(s2));
            }

            // Both non‐numeric → qualifier rank, then trailing number
            if (!s1Num && !s2Num) {
                int rank1 = getQualifierRank(s1);
                int rank2 = getQualifierRank(s2);

                if (rank1 != Integer.MIN_VALUE && rank2 != Integer.MIN_VALUE) {
                    int cmp = Integer.compare(rank1, rank2);
                    if (cmp != 0) return cmp;
                    // Same qualifier type → compare trailing number (e.g. Alpha1 vs Alpha2)
                    return Long.compare(extractTrailingNumber(s1), extractTrailingNumber(s2));
                }
                // At least one unknown → lexicographic
                return s1.compareToIgnoreCase(s2);
            }

            // One numeric, one not → numeric segment is "higher"
            // (a regular version part outranks a qualifier string)
            return s1Num ? 1 : -1;
        }

        /**
         * Returns the ranking of a known qualifier, or Integer.MIN_VALUE if unknown.
         * Also handles OSGi build qualifiers like "v20130125".
         */
        private int getQualifierRank(String segment) {
            if (segment == null) return 0; // missing = release

            String lower = segment.toLowerCase();

            // Direct match
            if (QUALIFIER_RANKS.containsKey(lower)) {
                return QUALIFIER_RANKS.get(lower);
            }
            // Strip trailing digits: "rc1" → "rc", "alpha2" → "alpha", "sp3" → "sp"
            String alphaPrefix = lower.replaceAll("\\d+$", "");
            if (QUALIFIER_RANKS.containsKey(alphaPrefix)) {
                return QUALIFIER_RANKS.get(alphaPrefix);
            }
            // OSGi build qualifier: v followed by digits (e.g. v20130125)
            if (lower.startsWith("v") && lower.length() > 1
                    && Character.isDigit(lower.charAt(1))) {
                return 0; // equivalent to release
            }

            return Integer.MIN_VALUE; // genuinely unknown
        }

        /** Extracts the trailing numeric portion of a qualifier token. */
        private long extractTrailingNumber(String s) {
            if (s == null || s.isEmpty()) return 0;
            int start = s.length();
            while (start > 0 && Character.isDigit(s.charAt(start - 1))) {
                start--;
            }
            if (start == s.length()) return 0; // no trailing digits
            try {
                return Long.parseLong(s.substring(start));
            } catch (NumberFormatException e) {
                return 0;
            }
        }

        private boolean isNumeric(String s) {
            if (s == null || s.isEmpty()) return false;
            for (int i = 0; i < s.length(); i++) {
                if (!Character.isDigit(s.charAt(i))) return false;
            }
            return true;
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  ManifestReader — Reads artifact info from JAR META-INF (selective use)
    // ═══════════════════════════════════════════════════════════════════════════

    static class ManifestReader {

        /**
         * Attempts to read artifact name and version from JAR metadata.
         * Lookup priority:
         * <ol>
         *   <li>META-INF/maven/ ** /pom.properties  →  artifactId + version</li>
         *   <li>Bundle-SymbolicName + Bundle-Version  (OSGi)</li>
         *   <li>Implementation-Title + Implementation-Version</li>
         * </ol>
         *
         * @return String[]{name, version}, either value may be null; or null if
         *         nothing useful was found.
         */
        static String[] readNameAndVersion(File jarFile) {
            try (JarFile jar = new JarFile(jarFile)) {

                // 1. pom.properties (most reliable for Maven‐built JARs)
                String[] pomResult = tryPomProperties(jar);
                if (pomResult != null) return pomResult;

                // 2. & 3. — MANIFEST.MF attributes
                Manifest manifest = jar.getManifest();
                if (manifest != null) {
                    Attributes attrs = manifest.getMainAttributes();

                    // Bundle (OSGi)
                    String bundleName    = attrs.getValue("Bundle-SymbolicName");
                    String bundleVersion = attrs.getValue("Bundle-Version");
                    if (isUsable(bundleName) && isUsable(bundleVersion)) {
                        // Bundle-SymbolicName may carry directives: ";singleton:=true"
                        bundleName = bundleName.split(";")[0].trim();
                        return new String[]{ bundleName, bundleVersion.trim() };
                    }

                    // Implementation attrs
                    String implTitle   = attrs.getValue("Implementation-Title");
                    String implVersion = attrs.getValue("Implementation-Version");
                    if (isUsable(implTitle) && isUsable(implVersion)) {
                        return new String[]{ implTitle.trim(), implVersion.trim() };
                    }

                    // Version only (no title)
                    if (isUsable(implVersion)) {
                        return new String[]{ null, implVersion.trim() };
                    }
                    if (isUsable(bundleVersion)) {
                        return new String[]{ null, bundleVersion.trim() };
                    }
                }

            } catch (IOException e) {
                System.err.println("  Warning: Could not read manifest from "
                        + jarFile.getName() + ": " + e.getMessage());
            }
            return null;
        }

        /** Scans JAR entries for META-INF/maven/ * /pom.properties. */
        private static String[] tryPomProperties(JarFile jar) throws IOException {
            Enumeration<JarEntry> entries = jar.entries();
            while (entries.hasMoreElements()) {
                JarEntry entry = entries.nextElement();
                if (entry.getName().matches("META-INF/maven/.+/.+/pom\\.properties")) {
                    Properties props = new Properties();
                    try (InputStream is = jar.getInputStream(entry)) {
                        props.load(is);
                    }
                    String artifactId = props.getProperty("artifactId");
                    String version    = props.getProperty("version");
                    if (artifactId != null && version != null) {
                        return new String[]{ artifactId.trim(), version.trim() };
                    }
                }
            }
            return null;
        }

        private static boolean isUsable(String s) {
            return s != null && !s.trim().isEmpty();
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  CopyRecord — A single row in the CSV report
    // ═══════════════════════════════════════════════════════════════════════════

    static class CopyRecord {
        final String sourcePath;
        final Status status;
        final String jarFullName;
        final String artifactName;
        final String version;
        final String classifier;

        CopyRecord(String sourcePath, Status status, String jarFullName,
                   String artifactName, String version, String classifier) {
            this.sourcePath   = sourcePath;
            this.status       = status;
            this.jarFullName  = jarFullName;
            this.artifactName = artifactName;
            this.version      = version;
            this.classifier   = classifier;
        }

        String toCsvLine() {
            return escapeCsv(sourcePath) + ","
                 + status.name() + ","
                 + escapeCsv(jarFullName) + ","
                 + escapeCsv(artifactName) + ","
                 + escapeCsv(version) + ","
                 + escapeCsv(classifier);
        }

        private static String escapeCsv(String value) {
            if (value == null) value = "";
            if (value.contains(",") || value.contains("\"") || value.contains("\n")) {
                return "\"" + value.replace("\"", "\"\"") + "\"";
            }
            return value;
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  CsvReporter — Writes the list of CopyRecords to a timestamped CSV
    // ═══════════════════════════════════════════════════════════════════════════

    static class CsvReporter {

        static final String HEADER =
                "source_path,status,jar_full_name,artifact_name,version,classifier";

        /**
         * Writes records to {@code <destDir>/jar_copy_report_<timestamp>.csv}.
         * @return absolute path of the created CSV, or null on failure
         */
        static String write(List<CopyRecord> records, String destDir) {
            String timestamp = new SimpleDateFormat("yyyyMMdd_HHmmss").format(new Date());
            String fileName  = "jar_copy_report_" + timestamp + ".csv";
            File csvFile     = new File(destDir, fileName);

            try (PrintWriter writer = new PrintWriter(new FileWriter(csvFile))) {
                writer.println(HEADER);
                for (CopyRecord record : records) {
                    writer.println(record.toCsvLine());
                }
                return csvFile.getAbsolutePath();
            } catch (IOException e) {
                System.err.println("Error writing CSV report: " + e.getMessage());
                return null;
            }
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  FileFilter for .jar files
    // ═══════════════════════════════════════════════════════════════════════════

    private static final FileFilter JAR_FILTER = new FileFilter() {
        @Override
        public boolean accept(File f) {
            return f.isFile() && f.getName().toLowerCase().endsWith(".jar");
        }
    };

    // ═══════════════════════════════════════════════════════════════════════════
    //  Main
    // ═══════════════════════════════════════════════════════════════════════════

    public static void main(String[] args) {
        Scanner scanner = new Scanner(System.in);

        // ── 1. Parse CLI arguments ───────────────────────────────────────────
        String[] sourceDirs = DEFAULT_SOURCES;
        String   destDir    = DEFAULT_DEST;

        for (int i = 0; i < args.length; i++) {
            if ("--sources".equals(args[i]) && i + 1 < args.length) {
                sourceDirs = args[++i].split(",");
            } else if ("--dest".equals(args[i]) && i + 1 < args.length) {
                destDir = args[++i];
            } else if ("--help".equals(args[i]) || "-h".equals(args[i])) {
                printUsage();
                return;
            }
        }

        // ── 2. Print configuration ───────────────────────────────────────────
        println("═══════════════════════════════════════════════════════════════");
        println("  JAR Copy Manager");
        println("═══════════════════════════════════════════════════════════════");
        println("  Sources (in priority order):");
        for (int i = 0; i < sourceDirs.length; i++) {
            println("    [" + (i + 1) + "] " + sourceDirs[i]);
        }
        println("  Destination: " + destDir);
        println("───────────────────────────────────────────────────────────────");

        // ── 3. Validate / create destination ─────────────────────────────────
        File destFolder = new File(destDir);
        if (!destFolder.exists()) {
            if (destFolder.mkdirs()) {
                println("  Created destination directory: " + destDir);
            } else {
                System.err.println("  ERROR: Cannot create destination directory: " + destDir);
                return;
            }
        }

        // If destination already has JARs, offer to clear them
        File[] existingJars = destFolder.listFiles(JAR_FILTER);
        if (existingJars != null && existingJars.length > 0) {
            System.out.print("  Destination contains " + existingJars.length
                    + " existing JAR(s). Clear before copying? [Y/n]: ");
            String clearInput = scanner.nextLine().trim();
            if (clearInput.isEmpty() || clearInput.equalsIgnoreCase("Y")) {
                for (File f : existingJars) {
                    if (!f.delete()) {
                        System.err.println("  Warning: Could not delete " + f.getName());
                    }
                }
                println("  Cleared " + existingJars.length + " existing JAR(s).");
            }
        }

        // ── 4. Scan and parse all JARs ───────────────────────────────────────
        println("\n[Phase 0] Scanning source folders...\n");
        List<JarInfo> allJars = new ArrayList<JarInfo>();
        int totalScanned = 0;

        for (int i = 0; i < sourceDirs.length; i++) {
            File sourceFolder = new File(sourceDirs[i]);
            if (!sourceFolder.exists() || !sourceFolder.isDirectory()) {
                println("  WARNING: Source folder not found, skipping: " + sourceDirs[i]);
                continue;
            }

            File[] jarFiles = sourceFolder.listFiles(JAR_FILTER);
            if (jarFiles == null || jarFiles.length == 0) {
                println("  WARNING: No JAR files in: " + sourceDirs[i]);
                continue;
            }

            Arrays.sort(jarFiles); // consistent ordering

            for (File jarFile : jarFiles) {
                JarInfo info = JarParser.parse(jarFile, sourceDirs[i], i);
                if (info != null) {
                    allJars.add(info);
                    totalScanned++;
                }
            }
            println("  Scanned " + jarFiles.length + " JAR(s) from: " + sourceDirs[i]);
        }

        if (allJars.isEmpty()) {
            println("\n  No JAR files found in any source folder. Exiting.");
            return;
        }

        println("\n  Total JARs scanned: " + totalScanned);

        // Print parsed details table
        println("\n  Parsed JAR details:");
        String hdr = "  " + padRight("Artifact Name", 40)
                   + padRight("Version", 32)
                   + padRight("Classifier", 22)
                   + "Source";
        println(hdr);
        println("  " + repeat('-', hdr.length() - 2));
        for (JarInfo jar : allJars) {
            println("  " + padRight(jar.artifactName, 40)
                  + padRight(jar.version.isEmpty() ? "(none)" : jar.version, 32)
                  + padRight(jar.classifier.isEmpty() ? "-" : jar.classifier, 22)
                  + jar.sourceDir + "/" + jar.fullFileName);
        }

        // ── 5. Group by artifact identity ────────────────────────────────────
        Map<String, List<JarInfo>> groups = new LinkedHashMap<String, List<JarInfo>>();
        for (JarInfo jar : allJars) {
            String key = jar.getGroupKey();
            List<JarInfo> list = groups.get(key);
            if (list == null) {
                list = new ArrayList<JarInfo>();
                groups.put(key, list);
            }
            list.add(jar);
        }

        // ── 6. Phase 1 — Exact duplicate resolution ─────────────────────────
        println("\n[Phase 1] Resolving exact duplicates...\n");

        List<CopyRecord> records = new ArrayList<CopyRecord>();
        // Groups that have multiple distinct versions → Phase 2
        Map<String, List<JarInfo>> versionConflicts =
                new LinkedHashMap<String, List<JarInfo>>();
        // JARs selected for copying (after Phase 1, augmented in Phase 2)
        List<JarInfo> selectedJars = new ArrayList<JarInfo>();
        int dupsFound = 0;

        for (Map.Entry<String, List<JarInfo>> entry : groups.entrySet()) {
            List<JarInfo> jars = entry.getValue();

            // Sub‐group by version
            Map<String, List<JarInfo>> byVersion =
                    new LinkedHashMap<String, List<JarInfo>>();
            for (JarInfo jar : jars) {
                List<JarInfo> vList = byVersion.get(jar.version);
                if (vList == null) {
                    vList = new ArrayList<JarInfo>();
                    byVersion.put(jar.version, vList);
                }
                vList.add(jar);
            }

            // Within each version sub‐group keep highest priority only
            Map<String, JarInfo> versionReps =
                    new LinkedHashMap<String, JarInfo>();

            for (Map.Entry<String, List<JarInfo>> vEntry : byVersion.entrySet()) {
                String version = vEntry.getKey();
                List<JarInfo> sameVer = vEntry.getValue();

                // Sort: lowest folderIndex first (highest priority),
                //        then non‐browser‐dup before browser‐dup
                Collections.sort(sameVer, new Comparator<JarInfo>() {
                    @Override
                    public int compare(JarInfo a, JarInfo b) {
                        int cmp = Integer.compare(a.folderIndex, b.folderIndex);
                        if (cmp != 0) return cmp;
                        return Boolean.compare(a.isBrowserDuplicate, b.isBrowserDuplicate);
                    }
                });

                JarInfo keeper = sameVer.get(0);
                versionReps.put(version, keeper);

                for (int i = 1; i < sameVer.size(); i++) {
                    JarInfo skipped = sameVer.get(i);
                    records.add(new CopyRecord(
                            skipped.sourcePath.getPath(),
                            Status.SKIPPED_DUPLICATE,
                            skipped.fullFileName,
                            skipped.artifactName,
                            skipped.version,
                            skipped.classifier));
                    println("  SKIP (duplicate): " + skipped.fullFileName
                          + "  from " + skipped.sourceDir
                          + "  (keeping " + keeper.sourceDir + "/"
                          + keeper.fullFileName + ")");
                    dupsFound++;
                }
            }

            if (versionReps.size() == 1) {
                // Only one distinct version → directly selected
                selectedJars.add(versionReps.values().iterator().next());
            } else {
                // Multiple distinct versions → Phase 2
                versionConflicts.put(entry.getKey(),
                        new ArrayList<JarInfo>(versionReps.values()));
            }
        }

        if (dupsFound == 0) {
            println("  No exact duplicates found.");
        }

        // ── 7. Phase 2 — Version conflict resolution ────────────────────────
        if (!versionConflicts.isEmpty()) {
            println("\n[Phase 2] Version conflicts detected...\n");

            // 7a. Validate with MANIFEST.MF for conflict groups
            println("  Validating with MANIFEST.MF metadata...");
            for (Map.Entry<String, List<JarInfo>> entry : versionConflicts.entrySet()) {
                for (JarInfo jar : entry.getValue()) {
                    String[] mf = ManifestReader.readNameAndVersion(jar.sourcePath);
                    if (mf != null && mf[1] != null && !mf[1].equals(jar.version)) {
                        println("  Note: " + jar.fullFileName
                              + " — filename version=\"" + jar.version
                              + "\", manifest version=\"" + mf[1] + "\"");
                    }
                }
            }

            // 7b. Display version conflict summary
            println("");
            println("  ┌─────────────────────────────────────────────────────────┐");
            println("  │           VERSION CONFLICTS SUMMARY                     │");
            println("  └─────────────────────────────────────────────────────────┘");
            println("");

            List<Map.Entry<String, List<JarInfo>>> conflictEntries =
                    new ArrayList<Map.Entry<String, List<JarInfo>>>(
                            versionConflicts.entrySet());

            int groupNum = 1;
            for (Map.Entry<String, List<JarInfo>> entry : conflictEntries) {
                String key = entry.getKey();
                List<JarInfo> jars = entry.getValue();

                // Sort by version (ascending)
                Collections.sort(jars, new Comparator<JarInfo>() {
                    @Override
                    public int compare(JarInfo a, JarInfo b) {
                        return VersionComparator.INSTANCE.compare(a.version, b.version);
                    }
                });

                String displayName = key.contains("|")
                        ? key.replace("|", " [classifier: ") + "]"
                        : key;

                println("  [" + groupNum + "] " + displayName);
                for (int i = 0; i < jars.size(); i++) {
                    JarInfo jar = jars.get(i);
                    println("      " + i + ": " + padRight(jar.getDisplayVersion(), 30)
                          + "  <- " + jar.sourceDir + "/" + jar.fullFileName);
                }
                println("");
                groupNum++;
            }

            // 7c. Ask user for strategy
            println("  Select version resolution strategy:");
            println("    [L] Latest version  (default — press Enter)");
            println("    [O] Oldest version");
            println("    [A] Ask for each artifact");
            System.out.print("\n  Strategy [L/O/A]: ");

            String stratInput = scanner.nextLine().trim().toUpperCase();
            Strategy strategy;
            if ("O".equals(stratInput)) {
                strategy = Strategy.OLDEST;
            } else if ("A".equals(stratInput)) {
                strategy = Strategy.ASK_EACH;
            } else {
                strategy = Strategy.LATEST;
            }
            println("\n  Using strategy: " + strategy + "\n");

            // 7d. Resolve each conflict group
            for (Map.Entry<String, List<JarInfo>> entry : conflictEntries) {
                String key   = entry.getKey();
                List<JarInfo> jars = entry.getValue(); // already sorted by version

                JarInfo selected;

                switch (strategy) {
                    case OLDEST:
                        selected = jars.get(0);
                        println("  -> " + key + ": keeping OLDEST "
                              + selected.getDisplayVersion());
                        break;

                    case ASK_EACH:
                        String dName = key.contains("|")
                                ? key.replace("|", " [") + "]" : key;
                        println("  Select for: " + dName);
                        for (int i = 0; i < jars.size(); i++) {
                            JarInfo j = jars.get(i);
                            println("    " + i + ": " + j.getDisplayVersion()
                                  + "  <- " + j.sourceDir + "/" + j.fullFileName);
                        }
                        int choice = -1;
                        while (choice < 0 || choice >= jars.size()) {
                            System.out.print("  Enter choice [0-"
                                    + (jars.size() - 1) + "]: ");
                            try {
                                choice = Integer.parseInt(scanner.nextLine().trim());
                            } catch (NumberFormatException e) {
                                choice = -1;
                            }
                            if (choice < 0 || choice >= jars.size()) {
                                println("  Invalid choice. Try again.");
                            }
                        }
                        selected = jars.get(choice);
                        println("  -> Selected: " + selected.cleanFileName + "\n");
                        break;

                    default: // LATEST
                        selected = jars.get(jars.size() - 1);
                        println("  -> " + key + ": keeping LATEST "
                              + selected.getDisplayVersion());
                        break;
                }

                selectedJars.add(selected);

                // Mark non‐selected as SKIPPED_VERSION
                for (JarInfo jar : jars) {
                    if (jar != selected) {
                        records.add(new CopyRecord(
                                jar.sourcePath.getPath(),
                                Status.SKIPPED_VERSION,
                                jar.fullFileName,
                                jar.artifactName,
                                jar.version,
                                jar.classifier));
                    }
                }
            }
        } else {
            println("\n  No version conflicts found.\n");
        }

        // ── 8. Copy selected JARs to destination ────────────────────────────
        println("\n[Phase 3] Copying selected JARs to: " + destDir + "\n");

        int copied = 0, errors = 0;

        // Sort selected JARs by clean filename for neat output
        Collections.sort(selectedJars, new Comparator<JarInfo>() {
            @Override
            public int compare(JarInfo a, JarInfo b) {
                return a.cleanFileName.compareToIgnoreCase(b.cleanFileName);
            }
        });

        for (JarInfo jar : selectedJars) {
            File destFile = new File(destFolder, jar.cleanFileName);
            try {
                Files.copy(jar.sourcePath.toPath(), destFile.toPath(),
                           StandardCopyOption.REPLACE_EXISTING);
                records.add(new CopyRecord(
                        jar.sourcePath.getPath(),
                        Status.COPIED,
                        jar.cleanFileName,
                        jar.artifactName,
                        jar.version,
                        jar.classifier));
                println("  COPIED: " + padRight(jar.cleanFileName, 55)
                      + " <- " + jar.sourceDir);
                copied++;
            } catch (IOException e) {
                records.add(new CopyRecord(
                        jar.sourcePath.getPath(),
                        Status.ERROR,
                        jar.cleanFileName,
                        jar.artifactName,
                        jar.version,
                        jar.classifier));
                System.err.println("  ERROR copying " + jar.cleanFileName
                        + ": " + e.getMessage());
                errors++;
            }
        }

        // ── 9. Write CSV report ──────────────────────────────────────────────
        String csvPath = CsvReporter.write(records, destDir);

        // ── 10. Print summary ────────────────────────────────────────────────
        int skippedDup = 0, skippedVer = 0;
        for (CopyRecord r : records) {
            if (r.status == Status.SKIPPED_DUPLICATE) skippedDup++;
            if (r.status == Status.SKIPPED_VERSION)   skippedVer++;
        }

        println("\n═══════════════════════════════════════════════════════════════");
        println("  Summary");
        println("═══════════════════════════════════════════════════════════════");
        println("  Total JARs scanned:       " + totalScanned);
        println("  Copied:                   " + copied);
        println("  Skipped (duplicate):      " + skippedDup);
        println("  Skipped (version):        " + skippedVer);
        println("  Errors:                   " + errors);
        if (csvPath != null) {
            println("  CSV report:               " + csvPath);
        }
        println("═══════════════════════════════════════════════════════════════");

        scanner.close();
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  Utility methods
    // ═══════════════════════════════════════════════════════════════════════════

    private static void printUsage() {
        println("Usage: java JarCopyManager [OPTIONS]");
        println("");
        println("Options:");
        println("  --sources dir1,dir2,...   Source directories (comma-separated,");
        println("                           ordered by priority; first = highest)");
        println("  --dest dir               Destination directory");
        println("  --help, -h               Show this help message");
        println("");
        println("If no options provided, uses hardcoded defaults:");
        println("  Sources: " + Arrays.toString(DEFAULT_SOURCES));
        println("  Dest:    " + DEFAULT_DEST);
    }

    private static void println(String s) {
        System.out.println(s);
    }

    private static String padRight(String s, int width) {
        if (s == null) s = "";
        if (s.length() >= width) return s.substring(0, width - 1) + " ";
        StringBuilder sb = new StringBuilder(s);
        while (sb.length() < width) sb.append(' ');
        return sb.toString();
    }

    private static String repeat(char c, int count) {
        StringBuilder sb = new StringBuilder(count);
        for (int i = 0; i < count; i++) sb.append(c);
        return sb.toString();
    }
}
