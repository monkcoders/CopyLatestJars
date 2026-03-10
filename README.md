# JAR Copy Manager

A cross-platform toolkit for copying JAR files from multiple source folders to a single destination, with intelligent **duplicate detection** and **version conflict resolution**.

Available in **four implementations**: Java, Python, Bash, and Windows Batch — all producing the same behavior.

---

## Table of Contents

- [Goal](#goal)
- [Use Case](#use-case)
- [Behavior](#behavior)
  - [Phase 0 — Scan & Parse](#phase-0--scan--parse)
  - [Phase 1 — Exact Duplicate Resolution](#phase-1--exact-duplicate-resolution)
  - [Phase 2 — Version Conflict Resolution](#phase-2--version-conflict-resolution)
  - [Phase 3 — Copy & Report](#phase-3--copy--report)
- [JAR Name Parsing](#jar-name-parsing)
- [Version Comparison](#version-comparison)
- [Setup](#setup)
- [Usage](#usage)
  - [Java](#java)
  - [Python](#python)
  - [Bash](#bash)
  - [Windows Batch](#windows-batch)
- [Configuration](#configuration)
- [Output](#output)
- [File Structure](#file-structure)
- [Feature Comparison](#feature-comparison)

---

## Goal

Consolidate JAR files scattered across multiple directories into a single output folder, ensuring:

1. **No duplicate JARs** — When the same JAR (same artifact name + version) exists in multiple source folders, only one copy is kept based on folder priority.
2. **Version conflicts resolved** — When different versions of the same artifact exist, the user can choose to keep the **latest**, **oldest**, or **manually select** for each artifact.
3. **Full traceability** — Every JAR is logged with its status (copied, skipped, error) in a timestamped CSV report (Java and Python versions).

---

## Use Case

You have a project or deployment environment where JAR libraries are spread across multiple folders (e.g., different module outputs, third-party lib directories, or downloaded patches). You need to assemble a clean, deduplicated set of JARs into a single directory.

**Examples:**
- Merging library folders from multiple microservices into a shared classpath.
- Consolidating vendor-provided JARs with internal builds.
- Upgrading a dependency: multiple versions exist across directories; you want only the latest.

---

## Behavior

### Phase 0 — Scan & Parse

- Scans each source folder (in the specified priority order) for `.jar` files.
- Parses each JAR filename to extract: **artifact name**, **version**, and **classifier**.
- Displays a table of all parsed JARs.

### Phase 1 — Exact Duplicate Resolution

- Groups JARs by artifact identity (`artifactName` + `classifier`).
- Within each group, sub-groups by version.
- If the **same artifact + version** exists in multiple folders, only the one from the **highest-priority** (first-listed) folder is kept. Others are marked `SKIPPED_DUPLICATE`.
- Browser download duplicates (e.g., `gson-2.13.2 (1).jar`) are detected and skipped in favor of the clean filename.

### Phase 2 — Version Conflict Resolution

- If an artifact has **multiple distinct versions** across source folders (or within the same folder), all versions are listed in a grouped summary:

```
[1] commons-io
    0: v2.12.0   <- inputJars/input1/commons-io-2.12.0.jar
    1: v2.21.0   <- inputJars/input1/commons-io-2.21.0.jar
```

- The user is prompted to choose a resolution strategy:
  - **[L] Latest** (default) — Keeps the highest version for each artifact.
  - **[O] Oldest** — Keeps the lowest version.
  - **[A] Ask for each** — Shows each conflict group and lets the user type the index (0, 1, 2...) to select which version to keep.

### Phase 3 — Copy & Report

- Copies all selected JARs to the destination folder.
- Generates a timestamped CSV report (Java and Python only).
- Prints a summary of actions taken.

---

## JAR Name Parsing

The parser handles all common JAR naming conventions:

| Convention | Example | Parsed Name | Parsed Version |
|---|---|---|---|
| Maven standard | `commons-lang3-3.12.0.jar` | `commons-lang3` | `3.12.0` |
| With qualifier | `netty-all-4.1.86.Final.jar` | `netty-all` | `4.1.86.Final` |
| SNAPSHOT | `myapp-1.0.0-SNAPSHOT.jar` | `myapp` | `1.0.0-SNAPSHOT` |
| Pre-release | `spring-boot-3.0.0-RC1.jar` | `spring-boot` | `3.0.0-RC1` |
| OSGi underscore | `org.eclipse.core.runtime_3.26.100.v20220924.jar` | `org.eclipse.core.runtime` | `3.26.100.v20220924` |
| OSGi hyphen | `org.eclipse.emf.common-2.8.0.v20130125-0546.jar` | `org.eclipse.emf.common` | `2.8.0.v20130125-0546` |
| Dots in name | `jakarta.xml.bind-api-4.0.5.jar` | `jakarta.xml.bind-api` | `4.0.5` |
| Date-based | `mylib-20260311.jar` | `mylib` | `20260311` |
| 4-digit version | `sqlite-jdbc-3.40.0.0.jar` | `sqlite-jdbc` | `3.40.0.0` |
| Browser duplicate | `gson-2.13.2 (1).jar` | `gson` | `2.13.2` |
| No version | `guava.jar` | `guava` | *(empty)* |
| Classifier | `guava-31.1-jre.jar` | `guava` | `31.1` |

**Algorithm**: Find the first hyphen (or underscore) followed by a digit-starting multi-segment token — that marks the boundary between artifact name and version. Known version qualifiers (SNAPSHOT, RC, Alpha, Beta, Final, GA, etc.) remain part of the version; everything else becomes the classifier.

---

## Version Comparison

Versions are compared **segment-by-segment** with numeric awareness:

- Split version on `.`, `-`, `+` into segments.
- **Numeric segments** are compared as integers: `100 > 9`, `21 > 3`.
- **Qualifier segments** are ranked:
  - `Alpha (-50)` < `Beta (-40)` < `CR/RC (-20)` < `SNAPSHOT (-10)` < *release (0)* = `Final` = `GA` = `RELEASE` < `SP (+10)`
- Missing segments: `1.0 > 1.0-SNAPSHOT`, `1.0.1 > 1.0`.
- OSGi build qualifiers (`v20130125-0546`) are treated as release-equivalent.

---

## Setup

### Java (Java 8+)

```bash
# No build tool required — just javac
javac -d out src/JarCopyManager.java
```

Or use the provided script:
```bash
chmod +x run.sh
./run.sh
```

### Python (Python 3.6+)

```bash
# No installation required — uses only standard library
python3 jar_copy_manager.py --help
```

### Bash (Bash 4+)

Works on Linux, macOS, Git Bash (Windows), and WSL.

```bash
chmod +x jar_copy_manager.sh
bash jar_copy_manager.sh --help
```

### Windows Batch (Windows 7+)

```cmd
jar_copy_manager.bat --help
```

---

## Usage

All four implementations accept the same CLI arguments:

```
[tool] [--sources dir1,dir2,dir3] [--dest output_dir]
```

| Argument | Description | Default |
|---|---|---|
| `--sources` | Comma-separated source directories, ordered by priority (first = highest) | `inputJars/input1,inputJars/input2,inputJars/input3` |
| `--dest` | Destination directory | `outputJars/output1` |
| `--help`, `-h` | Show help message | — |

### Java

```bash
# Using defaults
./run.sh

# Custom paths
./run.sh --sources libs/core,libs/ext,libs/patch --dest build/classpath

# Or directly
java -cp out JarCopyManager --sources libs/core,libs/ext --dest build/classpath
```

### Python

```bash
# Using defaults
python3 jar_copy_manager.py

# Custom paths
python3 jar_copy_manager.py --sources libs/core,libs/ext,libs/patch --dest build/classpath
```

### Bash

```bash
# Using defaults
bash jar_copy_manager.sh

# Custom paths
bash jar_copy_manager.sh --sources libs/core,libs/ext,libs/patch --dest build/classpath
```

### Windows Batch

```cmd
REM Using defaults
jar_copy_manager.bat

REM Custom paths
jar_copy_manager.bat --sources libs\core,libs\ext,libs\patch --dest build\classpath
```

> **Note (Windows Batch):** Use backslashes (`\`) for directory paths on Windows.

---

## Configuration

### Hardcoded Defaults

Each script has hardcoded default paths near the top of the file. Modify these to match your environment:

| Script | Location | Variables |
|---|---|---|
| Java | `src/JarCopyManager.java` lines 39-44 | `DEFAULT_SOURCES[]`, `DEFAULT_DEST` |
| Python | `jar_copy_manager.py` lines 31-36 | `DEFAULT_SOURCES`, `DEFAULT_DEST` |
| Bash | `jar_copy_manager.sh` lines 29-30 | `DEFAULT_SOURCES`, `DEFAULT_DEST` |
| Batch | `jar_copy_manager.bat` lines 16-17 | `DEFAULT_SOURCES`, `DEFAULT_DEST` |

### Version Strategy

The default strategy is **Latest** (press Enter at the prompt). To change the default, modify the strategy prompt logic in the source. All implementations prompt the user during runtime.

---

## Output

### Console Output

```
═══════════════════════════════════════════════════════════════
  JAR Copy Manager
═══════════════════════════════════════════════════════════════
  Sources (in priority order):
    [1] inputJars/input1
    [2] inputJars/input2
    [3] inputJars/input3
  Destination: outputJars/output1
───────────────────────────────────────────────────────────────

[Phase 0] Scanning source folders...
  ...

[Phase 1] Resolving exact duplicates...
  SKIP (duplicate): commons-io-2.21.0.jar  from inputJars/input2  (keeping inputJars/input1/...)
  ...

[Phase 2] Version conflicts detected...
  [1] commons-io
      0: v2.12.0   <- inputJars/input1/commons-io-2.12.0.jar
      1: v2.21.0   <- inputJars/input1/commons-io-2.21.0.jar
  ...
  Strategy [L/O/A]: L
  -> commons-io: keeping LATEST v2.21.0
  ...

[Phase 3] Copying selected JARs to: outputJars/output1
  COPIED: commons-io-2.21.0.jar                <- inputJars/input1
  ...

═══════════════════════════════════════════════════════════════
  Summary
═══════════════════════════════════════════════════════════════
  Total JARs scanned:       21
  Copied:                   10
  Skipped (duplicate):      4
  Skipped (version):        7
  Errors:                   0
  CSV report:               .../jar_copy_report_20260311_014522.csv
═══════════════════════════════════════════════════════════════
```

### CSV Report (Java & Python only)

Generated at `<dest>/jar_copy_report_<yyyyMMdd_HHmmss>.csv`:

| source_path | status | jar_full_name | artifact_name | version | classifier |
|---|---|---|---|---|---|
| inputJars/input1/commons-io-2.21.0.jar | COPIED | commons-io-2.21.0.jar | commons-io | 2.21.0 | |
| inputJars/input2/commons-io-2.21.0.jar | SKIPPED_DUPLICATE | commons-io-2.21.0.jar | commons-io | 2.21.0 | |
| inputJars/input1/commons-io-2.12.0.jar | SKIPPED_VERSION | commons-io-2.12.0.jar | commons-io | 2.12.0 | |

---

## File Structure

```
CopyLatestJars/
├── src/
│   └── JarCopyManager.java         # Java implementation (full features + CSV)
├── jar_copy_manager.py              # Python implementation (full features + CSV)
├── jar_copy_manager.sh              # Bash implementation (no CSV)
├── jar_copy_manager.bat             # Windows Batch implementation (no CSV)
├── run.sh                           # Helper: compile & run Java version
├── README.md                        # This file
├── inputJars/                       # Sample source folders
│   ├── input1/                      #   Priority 1 (highest)
│   ├── input2/                      #   Priority 2
│   └── input3/                      #   Priority 3
└── outputJars/
    └── output1/                     # Default destination
```

---

## Feature Comparison

| Feature | Java | Python | Bash | Batch |
|---|---|---|---|---|
| JAR filename parsing | Full | Full | Full | Full |
| Hyphen + underscore separators | Yes | Yes | Yes | Yes |
| Browser duplicate detection | Yes | Yes | Yes | Yes |
| Version qualifiers (SNAPSHOT, RC, etc.) | Yes | Yes | Yes | Partial |
| Classifier detection | Yes | Yes | No | No |
| MANIFEST.MF validation | Yes | Yes | No | No |
| Numeric version comparison | Yes | Yes | Yes | Yes |
| Qualifier-aware comparison | Full | Full | Full | Partial |
| Interactive strategy prompt | Yes | Yes | Yes | Yes |
| CSV report | Yes | Yes | No | No |
| External dependencies | None | None | None | None |
| Min runtime | Java 8 | Python 3.6 | Bash 4 | Windows 7 |

---

## Edge Cases Handled

| Edge Case | Handling |
|---|---|
| No version in filename (`guava.jar`) | Treated as versionless; deduped by exact filename |
| Browser duplicate (`gson-2.13.2 (1).jar`) | Suffix stripped; treated as same artifact+version |
| OSGi qualifier (`2.8.0.v20130125-0546`) | Included in version; compared segment-by-segment |
| Name contains digits (`commons-lang3`) | Parsed correctly (version starts at `3.12.0`, not `3`) |
| 3-digit minor (`3.6.100`) | Compared numerically (`100 > 9`) |
| Empty source folder | Warning printed, skipped |
| Missing destination | Created automatically |
| Destination has existing JARs | User prompted to clear before copying |
| Same artifact+version from multiple folders | Priority-based: first folder wins |
| 800+ JARs | Filename parsing is instant; MANIFEST read only for conflicts |
