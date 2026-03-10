#!/usr/bin/env python3
"""
JarCopyManager - Copies JAR files from multiple source folders to a destination,
handling duplicates and version conflicts with configurable resolution strategy.

Features:
  - Parses artifact name, version, and classifier from JAR filenames
  - Supports Maven, OSGi, underscore-separated, and classifier-based naming
  - Handles SNAPSHOT, RC, Alpha, Beta, Final, GA, RELEASE, milestone qualifiers
  - Browser download duplicate detection (e.g., "file (1).jar")
  - Numeric segment-by-segment version comparison
  - MANIFEST.MF/pom.properties validation for version-conflict groups
  - Interactive version conflict resolution (Latest / Oldest / Ask each)
  - Timestamped CSV report of all actions

Usage:
  python jar_copy_manager.py [--sources dir1,dir2,...] [--dest dir]
  python jar_copy_manager.py                           (uses hardcoded defaults)

Python 3.6+ compatible. No external dependencies.
"""

import os
import re
import sys
import csv
import shutil
import zipfile
import argparse
from collections import OrderedDict
from datetime import datetime
from configparser import ConfigParser

# ==============================================================================
#  Configuration - Change these defaults as needed
# ==============================================================================

DEFAULT_SOURCES = [
    "inputJars/input1",
    "inputJars/input2",
    "inputJars/input3",
]
DEFAULT_DEST = "outputJars/output1"

# ==============================================================================
#  Status and Strategy Enums (as strings for Python 3.6 compat)
# ==============================================================================

STATUS_COPIED = "COPIED"
STATUS_SKIPPED_DUPLICATE = "SKIPPED_DUPLICATE"
STATUS_SKIPPED_VERSION = "SKIPPED_VERSION"
STATUS_ERROR = "ERROR"

STRATEGY_LATEST = "LATEST"
STRATEGY_OLDEST = "OLDEST"
STRATEGY_ASK_EACH = "ASK_EACH"


# ==============================================================================
#  JarInfo - Represents a parsed JAR file
# ==============================================================================

class JarInfo:
    """Holds parsed metadata for a single JAR file."""

    def __init__(self, artifact_name, version, classifier, full_file_name,
                 clean_file_name, source_path, source_dir, folder_index,
                 is_browser_duplicate):
        self.artifact_name = artifact_name
        self.version = version
        self.classifier = classifier
        self.full_file_name = full_file_name
        self.clean_file_name = clean_file_name
        self.source_path = source_path
        self.source_dir = source_dir
        self.folder_index = folder_index
        self.is_browser_duplicate = is_browser_duplicate

    def get_group_key(self):
        """Grouping key: artifactName or artifactName|classifier."""
        if self.classifier:
            return self.artifact_name + "|" + self.classifier
        return self.artifact_name

    def get_display_version(self):
        """Human-readable version label."""
        return "(no version)" if not self.version else "v" + self.version

    def __repr__(self):
        return "{} [{} from {}]".format(
            self.clean_file_name, self.get_display_version(), self.source_dir)


# ==============================================================================
#  JarParser - Parses JAR filenames into JarInfo objects
# ==============================================================================

# Multi-segment version start: digit followed by (dot + word-chars) 1+ times
_VERSION_MULTI_SEGMENT = re.compile(r"^\d+(\.\w+)+")

# Date-based version: 4+ digits, optionally dot-separated sub-parts
_DATE_VERSION = re.compile(r"^\d{4,}(\.\d+)*$")

# Browser duplicate suffix: " (1)", " (2)", etc. at end of base name
_BROWSER_DUP_SUFFIX = re.compile(r"\s*\(\d+\)$")

# Known version qualifier tokens (case-insensitive)
_VERSION_QUALIFIER = re.compile(
    r"(?i)^(SNAPSHOT|RC\d*|CR\d*|M\d+|Alpha\d*|Beta\d*|Final|"
    r"RELEASE|GA|SP\d+|incubating|build\d*|r\d+|v\d[\w.]*)$"
)

# Pure numeric token
_PURE_NUMERIC = re.compile(r"^\d+$")

# Date-like token in version
_DATE_TOKEN = re.compile(r"^\d{8,}(\.\d+)?$")


def _is_version_start(token):
    """Does the token look like the start of a version string?"""
    if _VERSION_MULTI_SEGMENT.match(token):
        return True
    return bool(_DATE_VERSION.match(token))


def _is_version_qualifier(token):
    """Is this hyphen-delimited token a version qualifier (not a classifier)?"""
    return bool(
        _VERSION_QUALIFIER.match(token)
        or _PURE_NUMERIC.match(token)
        or _DATE_TOKEN.match(token)
    )


def _try_parse_separator(base_name, separator):
    """
    Tries to split base_name into (artifact_name, version, classifier)
    using the given separator character.

    Returns a tuple (name, version, classifier) or None if no version found.
    """
    sep_re = re.escape(separator)
    tokens = re.split(sep_re, base_name)

    if len(tokens) < 2:
        return None

    # Find the first token (index >= 1) that looks like a version start
    version_index = -1
    for i in range(1, len(tokens)):
        if _is_version_start(tokens[i]):
            version_index = i
            break

    if version_index < 0:
        return None

    # Artifact name = tokens[0..version_index-1] joined by separator
    artifact_name = separator.join(tokens[:version_index])

    # Extract versionAndRest from original string to preserve internal hyphens
    split_pos = sum(len(tokens[i]) + len(separator) for i in range(version_index))
    version_and_rest = base_name[split_pos:]

    # Split versionAndRest by "-" to separate version core + qualifiers from classifier
    v_tokens = version_and_rest.split("-")
    version_parts = [v_tokens[0]]  # version core
    classifier = ""

    for i in range(1, len(v_tokens)):
        if _is_version_qualifier(v_tokens[i]):
            version_parts.append(v_tokens[i])
        else:
            classifier = "-".join(v_tokens[i:])
            break

    return (artifact_name, "-".join(version_parts), classifier)


def parse_jar(jar_path, source_dir, folder_index):
    """
    Parses a JAR file path into a JarInfo object.

    Algorithm:
      1. Strip .jar extension
      2. Strip browser-duplicate suffix (" (N)")
      3. Try hyphen-separated parsing, then underscore-separated
      4. Find the first token that looks like a version start
      5. Separate version qualifiers from classifiers
    """
    filename = os.path.basename(jar_path)

    if not filename.lower().endswith(".jar"):
        return None

    # Strip .jar extension
    base_name = filename[:-4]

    # Detect and strip browser duplicate suffix
    is_browser_dup = bool(_BROWSER_DUP_SUFFIX.search(base_name))
    clean_base = _BROWSER_DUP_SUFFIX.sub("", base_name)
    clean_file_name = clean_base + ".jar"

    # Try hyphen-separated parsing first, then underscore
    parsed = _try_parse_separator(clean_base, "-")
    if parsed is None:
        parsed = _try_parse_separator(clean_base, "_")

    if parsed is not None:
        artifact_name, version, classifier = parsed
    else:
        # Versionless JAR
        artifact_name = clean_base
        version = ""
        classifier = ""

    return JarInfo(
        artifact_name=artifact_name,
        version=version,
        classifier=classifier,
        full_file_name=filename,
        clean_file_name=clean_file_name,
        source_path=jar_path,
        source_dir=source_dir,
        folder_index=folder_index,
        is_browser_duplicate=is_browser_dup,
    )


# ==============================================================================
#  VersionComparator - Segment-by-segment numeric version comparison
# ==============================================================================

# Qualifier ranking (higher number = newer / more stable)
_QUALIFIER_RANKS = {
    "alpha": -50, "a": -50,
    "beta": -40, "b": -40,
    "milestone": -30, "m": -30,
    "cr": -20, "rc": -20,
    "snapshot": -10,
    "": 0,
    "final": 0, "ga": 0, "release": 0,
    "sp": 10,
}


def _get_qualifier_rank(segment):
    """
    Returns the ranking of a known qualifier, or None if unknown.
    """
    if segment is None:
        return 0  # missing = release

    lower = segment.lower()

    # Direct match
    if lower in _QUALIFIER_RANKS:
        return _QUALIFIER_RANKS[lower]

    # Strip trailing digits: "rc1" -> "rc", "alpha2" -> "alpha", "sp3" -> "sp"
    alpha_prefix = re.sub(r"\d+$", "", lower)
    if alpha_prefix in _QUALIFIER_RANKS:
        return _QUALIFIER_RANKS[alpha_prefix]

    # OSGi build qualifier: v followed by digits (e.g. v20130125)
    if lower.startswith("v") and len(lower) > 1 and lower[1].isdigit():
        return 0  # equivalent to release

    return None  # genuinely unknown


def _extract_trailing_number(s):
    """Extracts the trailing numeric portion of a qualifier token."""
    if not s:
        return 0
    match = re.search(r"(\d+)$", s)
    return int(match.group(1)) if match else 0


def _is_numeric(s):
    """Check if string is purely numeric."""
    return s is not None and s.isdigit()


def _compare_segments(s1, s2):
    """
    Compares two individual version segments.
    Returns negative if s1 < s2, positive if s1 > s2, 0 if equal.
    """
    if s1 is None and s2 is None:
        return 0

    s1_num = s1 is not None and _is_numeric(s1)
    s2_num = s2 is not None and _is_numeric(s2)

    # Handle missing (None) segments
    if s1 is None:
        if s2_num:
            return -1  # missing < numeric
        rank2 = _get_qualifier_rank(s2)
        if rank2 is not None and rank2 < 0:
            return 1  # missing > pre-release
        return -1
    if s2 is None:
        if s1_num:
            return 1
        rank1 = _get_qualifier_rank(s1)
        if rank1 is not None and rank1 < 0:
            return -1
        return 1

    # Both numeric
    if s1_num and s2_num:
        return (int(s1) > int(s2)) - (int(s1) < int(s2))

    # Both non-numeric
    if not s1_num and not s2_num:
        rank1 = _get_qualifier_rank(s1)
        rank2 = _get_qualifier_rank(s2)

        if rank1 is not None and rank2 is not None:
            if rank1 != rank2:
                return (rank1 > rank2) - (rank1 < rank2)
            # Same qualifier type -> compare trailing number
            n1 = _extract_trailing_number(s1)
            n2 = _extract_trailing_number(s2)
            return (n1 > n2) - (n1 < n2)
        # At least one unknown -> lexicographic
        l1, l2 = s1.lower(), s2.lower()
        return (l1 > l2) - (l1 < l2)

    # One numeric, one not -> numeric is "higher"
    return 1 if s1_num else -1


def compare_versions(v1, v2):
    """
    Compares two version strings segment-by-segment.
    Returns negative if v1 < v2, positive if v1 > v2, 0 if equal.
    """
    if v1 == v2:
        return 0
    if v1 is None and v2 is None:
        return 0
    if v1 is None:
        return -1
    if v2 is None:
        return 1

    seg1 = re.split(r"[.\-+]", v1) if v1 else []
    seg2 = re.split(r"[.\-+]", v2) if v2 else []
    max_len = max(len(seg1), len(seg2))

    for i in range(max_len):
        s1 = seg1[i] if i < len(seg1) else None
        s2 = seg2[i] if i < len(seg2) else None
        cmp = _compare_segments(s1, s2)
        if cmp != 0:
            return cmp
    return 0


def _version_sort_key(jar_info):
    """Sort key for JarInfo objects by version (for use with sorted/sort)."""
    import functools

    class _VersionKey:
        def __init__(self, version):
            self.version = version

        def __lt__(self, other):
            return compare_versions(self.version, other.version) < 0

        def __gt__(self, other):
            return compare_versions(self.version, other.version) > 0

        def __eq__(self, other):
            return compare_versions(self.version, other.version) == 0

        def __le__(self, other):
            return compare_versions(self.version, other.version) <= 0

        def __ge__(self, other):
            return compare_versions(self.version, other.version) >= 0

    return _VersionKey(jar_info.version)


# ==============================================================================
#  ManifestReader - Reads artifact info from JAR META-INF (selective use)
# ==============================================================================

def read_manifest_name_version(jar_path):
    """
    Attempts to read artifact name and version from JAR metadata.
    Lookup priority:
      1. META-INF/maven/**/pom.properties  -> artifactId + version
      2. Bundle-SymbolicName + Bundle-Version  (OSGi)
      3. Implementation-Title + Implementation-Version

    Returns (name, version) tuple. Either value may be None.
    Returns None if nothing useful found.
    """
    try:
        with zipfile.ZipFile(jar_path, 'r') as zf:
            # 1. pom.properties
            for entry_name in zf.namelist():
                if re.match(r"META-INF/maven/.+/.+/pom\.properties$", entry_name):
                    try:
                        data = zf.read(entry_name).decode('utf-8', errors='replace')
                        props = {}
                        for line in data.splitlines():
                            line = line.strip()
                            if line and not line.startswith('#'):
                                if '=' in line:
                                    k, v = line.split('=', 1)
                                    props[k.strip()] = v.strip()
                        artifact_id = props.get('artifactId')
                        version = props.get('version')
                        if artifact_id and version:
                            return (artifact_id, version)
                    except Exception:
                        pass

            # 2. & 3. MANIFEST.MF
            if 'META-INF/MANIFEST.MF' in zf.namelist():
                try:
                    manifest_data = zf.read('META-INF/MANIFEST.MF').decode(
                        'utf-8', errors='replace')
                    attrs = _parse_manifest(manifest_data)

                    # Bundle (OSGi)
                    bundle_name = attrs.get('Bundle-SymbolicName', '')
                    bundle_version = attrs.get('Bundle-Version', '')
                    if bundle_name and bundle_version:
                        bundle_name = bundle_name.split(';')[0].strip()
                        return (bundle_name, bundle_version.strip())

                    # Implementation attrs
                    impl_title = attrs.get('Implementation-Title', '')
                    impl_version = attrs.get('Implementation-Version', '')
                    if impl_title and impl_version:
                        return (impl_title.strip(), impl_version.strip())

                    if impl_version:
                        return (None, impl_version.strip())
                    if bundle_version:
                        return (None, bundle_version.strip())
                except Exception:
                    pass

    except (zipfile.BadZipFile, IOError, OSError) as e:
        print("  Warning: Could not read manifest from {}: {}".format(
            os.path.basename(jar_path), e), file=sys.stderr)

    return None


def _parse_manifest(manifest_text):
    """
    Parses MANIFEST.MF text into a dict of attribute -> value.
    Handles continuation lines (starting with a space).
    """
    attrs = {}
    current_key = None
    current_value = ""

    for line in manifest_text.splitlines():
        if line.startswith(' ') and current_key is not None:
            # Continuation line
            current_value += line[1:]
        else:
            # Save previous attr
            if current_key is not None:
                attrs[current_key] = current_value
            if ':' in line:
                key, val = line.split(':', 1)
                current_key = key.strip()
                current_value = val.strip()
            else:
                current_key = None
                current_value = ""

    if current_key is not None:
        attrs[current_key] = current_value

    return attrs


# ==============================================================================
#  CopyRecord - A single row in the CSV report
# ==============================================================================

class CopyRecord:
    """Represents a single row in the CSV report."""

    def __init__(self, source_path, status, jar_full_name, artifact_name,
                 version, classifier):
        self.source_path = source_path
        self.status = status
        self.jar_full_name = jar_full_name
        self.artifact_name = artifact_name
        self.version = version
        self.classifier = classifier

    def to_row(self):
        """Returns list for csv.writer."""
        return [
            self.source_path,
            self.status,
            self.jar_full_name,
            self.artifact_name,
            self.version,
            self.classifier,
        ]


# ==============================================================================
#  CsvReporter - Writes CopyRecords to a timestamped CSV
# ==============================================================================

CSV_HEADER = ["source_path", "status", "jar_full_name", "artifact_name",
              "version", "classifier"]


def write_csv_report(records, dest_dir):
    """
    Writes records to <dest_dir>/jar_copy_report_<timestamp>.csv.
    Returns the absolute path of the created CSV, or None on failure.
    """
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    file_name = "jar_copy_report_{}.csv".format(timestamp)
    csv_path = os.path.join(dest_dir, file_name)

    try:
        with open(csv_path, 'w', newline='') as f:
            writer = csv.writer(f)
            writer.writerow(CSV_HEADER)
            for record in records:
                writer.writerow(record.to_row())
        return os.path.abspath(csv_path)
    except IOError as e:
        print("Error writing CSV report: {}".format(e), file=sys.stderr)
        return None


# ==============================================================================
#  Utility functions
# ==============================================================================

def pad_right(s, width):
    """Pad string to given width, truncating if too long."""
    if s is None:
        s = ""
    if len(s) >= width:
        return s[:width - 1] + " "
    return s + " " * (width - len(s))


def list_jars(directory):
    """Lists all .jar files in a directory (non-recursive), sorted."""
    if not os.path.isdir(directory):
        return []
    jars = [
        os.path.join(directory, f)
        for f in sorted(os.listdir(directory))
        if f.lower().endswith(".jar") and os.path.isfile(os.path.join(directory, f))
    ]
    return jars


def safe_input(prompt):
    """Read input, handling EOF gracefully."""
    try:
        return input(prompt)
    except EOFError:
        return ""


# ==============================================================================
#  Main
# ==============================================================================

def main():
    # -- 1. Parse CLI arguments ------------------------------------------------
    parser = argparse.ArgumentParser(
        description="JAR Copy Manager - Copy JARs handling duplicates and versions",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="If no options provided, uses hardcoded defaults.\n"
               "  Sources: {}\n  Dest:    {}".format(DEFAULT_SOURCES, DEFAULT_DEST),
    )
    parser.add_argument(
        "--sources", type=str, default=None,
        help="Comma-separated source directories (ordered by priority; first = highest)",
    )
    parser.add_argument(
        "--dest", type=str, default=None,
        help="Destination directory",
    )
    args = parser.parse_args()

    source_dirs = args.sources.split(",") if args.sources else list(DEFAULT_SOURCES)
    dest_dir = args.dest if args.dest else DEFAULT_DEST

    # -- 2. Print configuration ------------------------------------------------
    print("=" * 63)
    print("  JAR Copy Manager (Python)")
    print("=" * 63)
    print("  Sources (in priority order):")
    for i, sd in enumerate(source_dirs):
        print("    [{}] {}".format(i + 1, sd))
    print("  Destination: {}".format(dest_dir))
    print("-" * 63)

    # -- 3. Validate / create destination --------------------------------------
    if not os.path.exists(dest_dir):
        try:
            os.makedirs(dest_dir)
            print("  Created destination directory: {}".format(dest_dir))
        except OSError as e:
            print("  ERROR: Cannot create destination: {}".format(e),
                  file=sys.stderr)
            sys.exit(1)

    existing_jars = list_jars(dest_dir)
    if existing_jars:
        resp = safe_input(
            "  Destination contains {} existing JAR(s). "
            "Clear before copying? [Y/n]: ".format(len(existing_jars))
        ).strip()
        if not resp or resp.upper() == "Y":
            for f in existing_jars:
                try:
                    os.remove(f)
                except OSError:
                    print("  Warning: Could not delete {}".format(
                        os.path.basename(f)), file=sys.stderr)
            print("  Cleared {} existing JAR(s).".format(len(existing_jars)))

    # -- 4. Scan and parse all JARs --------------------------------------------
    print("\n[Phase 0] Scanning source folders...\n")
    all_jars = []
    total_scanned = 0

    for i, sd in enumerate(source_dirs):
        if not os.path.isdir(sd):
            print("  WARNING: Source folder not found, skipping: {}".format(sd))
            continue

        jar_files = list_jars(sd)
        if not jar_files:
            print("  WARNING: No JAR files in: {}".format(sd))
            continue

        for jar_path in jar_files:
            info = parse_jar(jar_path, sd, i)
            if info is not None:
                all_jars.append(info)
                total_scanned += 1

        print("  Scanned {} JAR(s) from: {}".format(len(jar_files), sd))

    if not all_jars:
        print("\n  No JAR files found in any source folder. Exiting.")
        sys.exit(0)

    print("\n  Total JARs scanned: {}".format(total_scanned))

    # Print parsed details table
    print("\n  Parsed JAR details:")
    hdr = "  {}{}{}{}".format(
        pad_right("Artifact Name", 40),
        pad_right("Version", 32),
        pad_right("Classifier", 22),
        "Source",
    )
    print(hdr)
    print("  " + "-" * (len(hdr) - 2))
    for jar in all_jars:
        print("  {}{}{}{}".format(
            pad_right(jar.artifact_name, 40),
            pad_right(jar.version if jar.version else "(none)", 32),
            pad_right(jar.classifier if jar.classifier else "-", 22),
            jar.source_dir + "/" + jar.full_file_name,
        ))

    # -- 5. Group by artifact identity -----------------------------------------
    groups = OrderedDict()
    for jar in all_jars:
        key = jar.get_group_key()
        if key not in groups:
            groups[key] = []
        groups[key].append(jar)

    # -- 6. Phase 1 - Exact duplicate resolution -------------------------------
    print("\n[Phase 1] Resolving exact duplicates...\n")

    records = []
    version_conflicts = OrderedDict()
    selected_jars = []
    dups_found = 0

    for key, jars in groups.items():
        # Sub-group by version
        by_version = OrderedDict()
        for jar in jars:
            if jar.version not in by_version:
                by_version[jar.version] = []
            by_version[jar.version].append(jar)

        # Within each version sub-group keep highest priority only
        version_reps = OrderedDict()

        for version, same_ver in by_version.items():
            # Sort: lowest folder_index first, then non-browser-dup before browser-dup
            same_ver.sort(key=lambda j: (j.folder_index, j.is_browser_duplicate))

            keeper = same_ver[0]
            version_reps[version] = keeper

            for skipped in same_ver[1:]:
                records.append(CopyRecord(
                    skipped.source_path,
                    STATUS_SKIPPED_DUPLICATE,
                    skipped.full_file_name,
                    skipped.artifact_name,
                    skipped.version,
                    skipped.classifier,
                ))
                print("  SKIP (duplicate): {}  from {}  (keeping {}/{})".format(
                    skipped.full_file_name, skipped.source_dir,
                    keeper.source_dir, keeper.full_file_name))
                dups_found += 1

        if len(version_reps) == 1:
            selected_jars.append(list(version_reps.values())[0])
        else:
            version_conflicts[key] = list(version_reps.values())

    if dups_found == 0:
        print("  No exact duplicates found.")

    # -- 7. Phase 2 - Version conflict resolution -----------------------------
    if version_conflicts:
        print("\n[Phase 2] Version conflicts detected...\n")

        # 7a. Validate with MANIFEST.MF for conflict groups
        print("  Validating with MANIFEST.MF metadata...")
        for key, jars in version_conflicts.items():
            for jar in jars:
                mf = read_manifest_name_version(jar.source_path)
                if mf and mf[1] and mf[1] != jar.version:
                    print('  Note: {} -- filename version="{}", '
                          'manifest version="{}"'.format(
                              jar.full_file_name, jar.version, mf[1]))

        # 7b. Display version conflict summary
        print("")
        print("  +-----------------------------------------------------------+")
        print("  |           VERSION CONFLICTS SUMMARY                       |")
        print("  +-----------------------------------------------------------+")
        print("")

        conflict_entries = list(version_conflicts.items())

        for group_num, (key, jars) in enumerate(conflict_entries, 1):
            # Sort by version (ascending)
            jars.sort(key=_version_sort_key)

            display_name = (key.replace("|", " [classifier: ") + "]"
                            if "|" in key else key)

            print("  [{}] {}".format(group_num, display_name))
            for i, jar in enumerate(jars):
                print("      {}: {}  <- {}/{}".format(
                    i, pad_right(jar.get_display_version(), 30),
                    jar.source_dir, jar.full_file_name))
            print("")

        # 7c. Ask user for strategy
        print("  Select version resolution strategy:")
        print("    [L] Latest version  (default - press Enter)")
        print("    [O] Oldest version")
        print("    [A] Ask for each artifact")

        strat_input = safe_input("\n  Strategy [L/O/A]: ").strip().upper()
        if strat_input == "O":
            strategy = STRATEGY_OLDEST
        elif strat_input == "A":
            strategy = STRATEGY_ASK_EACH
        else:
            strategy = STRATEGY_LATEST

        print("\n  Using strategy: {}\n".format(strategy))

        # 7d. Resolve each conflict group
        for key, jars in conflict_entries:
            # jars already sorted by version ascending

            if strategy == STRATEGY_OLDEST:
                selected = jars[0]
                print("  -> {}: keeping OLDEST {}".format(
                    key, selected.get_display_version()))

            elif strategy == STRATEGY_ASK_EACH:
                d_name = (key.replace("|", " [") + "]"
                          if "|" in key else key)
                print("  Select for: {}".format(d_name))
                for i, j in enumerate(jars):
                    print("    {}: {}  <- {}/{}".format(
                        i, j.get_display_version(),
                        j.source_dir, j.full_file_name))

                choice = -1
                while choice < 0 or choice >= len(jars):
                    raw = safe_input(
                        "  Enter choice [0-{}]: ".format(len(jars) - 1)
                    ).strip()
                    try:
                        choice = int(raw)
                    except (ValueError, TypeError):
                        choice = -1
                    if choice < 0 or choice >= len(jars):
                        print("  Invalid choice. Try again.")

                selected = jars[choice]
                print("  -> Selected: {}\n".format(selected.clean_file_name))

            else:  # LATEST
                selected = jars[-1]
                print("  -> {}: keeping LATEST {}".format(
                    key, selected.get_display_version()))

            selected_jars.append(selected)

            for jar in jars:
                if jar is not selected:
                    records.append(CopyRecord(
                        jar.source_path,
                        STATUS_SKIPPED_VERSION,
                        jar.full_file_name,
                        jar.artifact_name,
                        jar.version,
                        jar.classifier,
                    ))
    else:
        print("\n  No version conflicts found.\n")

    # -- 8. Copy selected JARs to destination ----------------------------------
    print("\n[Phase 3] Copying selected JARs to: {}\n".format(dest_dir))

    copied = 0
    errors = 0

    selected_jars.sort(key=lambda j: j.clean_file_name.lower())

    for jar in selected_jars:
        dest_file = os.path.join(dest_dir, jar.clean_file_name)
        try:
            shutil.copy2(jar.source_path, dest_file)
            records.append(CopyRecord(
                jar.source_path,
                STATUS_COPIED,
                jar.clean_file_name,
                jar.artifact_name,
                jar.version,
                jar.classifier,
            ))
            print("  COPIED: {} <- {}".format(
                pad_right(jar.clean_file_name, 55), jar.source_dir))
            copied += 1
        except (IOError, OSError) as e:
            records.append(CopyRecord(
                jar.source_path,
                STATUS_ERROR,
                jar.clean_file_name,
                jar.artifact_name,
                jar.version,
                jar.classifier,
            ))
            print("  ERROR copying {}: {}".format(
                jar.clean_file_name, e), file=sys.stderr)
            errors += 1

    # -- 9. Write CSV report ---------------------------------------------------
    csv_path = write_csv_report(records, dest_dir)

    # -- 10. Print summary -----------------------------------------------------
    skipped_dup = sum(1 for r in records if r.status == STATUS_SKIPPED_DUPLICATE)
    skipped_ver = sum(1 for r in records if r.status == STATUS_SKIPPED_VERSION)

    print("\n" + "=" * 63)
    print("  Summary")
    print("=" * 63)
    print("  Total JARs scanned:       {}".format(total_scanned))
    print("  Copied:                   {}".format(copied))
    print("  Skipped (duplicate):      {}".format(skipped_dup))
    print("  Skipped (version):        {}".format(skipped_ver))
    print("  Errors:                   {}".format(errors))
    if csv_path:
        print("  CSV report:               {}".format(csv_path))
    print("=" * 63)


if __name__ == "__main__":
    main()
