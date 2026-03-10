@echo off
setlocal EnableDelayedExpansion
REM ==========================================================================
REM  jar_copy_manager.bat - Copies JAR files from multiple source folders to
REM  a destination, handling duplicates and version conflicts.
REM
REM  Features:
REM    - Parses artifact name and version from JAR filenames
REM    - Supports Maven, OSGi, underscore-separated naming conventions
REM    - Handles SNAPSHOT, RC, Alpha, Beta, Final, GA qualifiers
REM    - Browser download duplicate detection
REM    - Numeric segment-by-segment version comparison
REM    - Interactive version conflict resolution (Latest / Oldest / Ask each)
REM    - No CSV generation (use Java or Python version for CSV)
REM
REM  Usage:
REM    jar_copy_manager.bat [--sources dir1,dir2,...] [--dest dir]
REM    jar_copy_manager.bat                          (uses hardcoded defaults)
REM
REM  Windows Batch script. Requires Windows 7+.
REM ==========================================================================

REM ── Configuration ──────────────────────────────────────────────────────────
set "DEFAULT_SOURCES=inputJars\input1,inputJars\input2,inputJars\input3"
set "DEFAULT_DEST=outputJars\output1"

REM ── Globals ────────────────────────────────────────────────────────────────
set "TOTAL_SCANNED=0"
set "TOTAL_COPIED=0"
set "TOTAL_SKIP_DUP=0"
set "TOTAL_SKIP_VER=0"
set "TOTAL_ERRORS=0"
set "JAR_COUNT=0"
set "SELECTED_COUNT=0"
set "CONFLICT_COUNT=0"

REM ── Parse CLI arguments ────────────────────────────────────────────────────
set "SOURCE_DIRS=%DEFAULT_SOURCES%"
set "DEST_DIR=%DEFAULT_DEST%"

:parse_args
if "%~1"=="" goto args_done
if /i "%~1"=="--sources" (
    set "SOURCE_DIRS=%~2"
    shift /1
    shift /1
    goto parse_args
)
if /i "%~1"=="--dest" (
    set "DEST_DIR=%~2"
    shift /1
    shift /1
    goto parse_args
)
if /i "%~1"=="--help" goto show_help
if /i "%~1"=="-h" goto show_help
echo Unknown option: %~1
exit /b 1

:show_help
echo Usage: jar_copy_manager.bat [--sources dir1,dir2,...] [--dest dir]
echo.
echo Options:
echo   --sources   Comma-separated source dirs (priority order; first = highest)
echo   --dest      Destination directory
echo   --help,-h   Show this help
echo.
echo Defaults: sources=%DEFAULT_SOURCES%  dest=%DEFAULT_DEST%
exit /b 0

:args_done

REM ── Print configuration ────────────────────────────────────────────────────
echo ===============================================================
echo   JAR Copy Manager (Batch)
echo ===============================================================
echo   Sources (in priority order):
set "_si=0"
for %%d in (%SOURCE_DIRS%) do (
    set /a "_si+=1"
    echo     [!_si!] %%d
)
echo   Destination: %DEST_DIR%
echo ---------------------------------------------------------------

REM ── Validate / create destination ──────────────────────────────────────────
if not exist "%DEST_DIR%" (
    mkdir "%DEST_DIR%" 2>nul
    if errorlevel 1 (
        echo   ERROR: Cannot create destination: %DEST_DIR% >&2
        exit /b 1
    )
    echo   Created destination directory: %DEST_DIR%
)

REM Count existing JARs
set "_exist_count=0"
for %%f in ("%DEST_DIR%\*.jar") do set /a "_exist_count+=1"
if !_exist_count! gtr 0 (
    set /p "_clear=  Destination contains !_exist_count! existing JAR(s). Clear before copying? [Y/n]: "
    if "!_clear!"=="" set "_clear=Y"
    if /i "!_clear!"=="Y" (
        del /q "%DEST_DIR%\*.jar" 2>nul
        echo   Cleared !_exist_count! existing JAR(s^).
    )
)

REM ── Phase 0: Scan and parse all JARs ───────────────────────────────────────
echo.
echo [Phase 0] Scanning source folders...
echo.

set "_folder_idx=0"
for %%d in (%SOURCE_DIRS%) do (
    if not exist "%%d" (
        echo   WARNING: Source folder not found, skipping: %%d
    ) else (
        set "_jc=0"
        for %%f in ("%%d\*.jar") do (
            set "_fn=%%~nxf"
            call :parse_jar "!_fn!" "%%d" "!_folder_idx!"
            set /a "_jc+=1"
            set /a "TOTAL_SCANNED+=1"
        )
        if !_jc!==0 (
            echo   WARNING: No JAR files in: %%d
        ) else (
            echo   Scanned !_jc! JAR(s^) from: %%d
        )
    )
    set /a "_folder_idx+=1"
)

if %TOTAL_SCANNED%==0 (
    echo.
    echo   No JAR files found in any source folder. Exiting.
    exit /b 0
)

echo.
echo   Total JARs scanned: %TOTAL_SCANNED%

REM Print parsed details
echo.
echo   Parsed JAR details:
echo   ---------------------------------------- -------------------------------- ----------------------------------------
echo   Artifact Name                            Version                          Source
echo   ---------------------------------------- -------------------------------- ----------------------------------------
for /L %%i in (0,1,!JAR_COUNT!) do (
    if defined JAR_ART_%%i (
        set "_v=!JAR_VER_%%i!"
        if "!_v!"=="" set "_v=(none)"
        call :print_jar_line "!JAR_ART_%%i!" "!_v!" "!JAR_SRCDIR_%%i!\!JAR_FN_%%i!"
    )
)

REM ── Phase 1: Exact duplicate resolution ────────────────────────────────────
echo.
echo [Phase 1] Resolving exact duplicates...
echo.

REM Collect unique artifact names
set "_unique_count=0"
for /L %%i in (0,1,!JAR_COUNT!) do (
    if defined JAR_ART_%%i (
        set "_art=!JAR_ART_%%i!"
        set "_found=0"
        for /L %%u in (0,1,!_unique_count!) do (
            if defined _UNIQUE_%%u (
                if "!_UNIQUE_%%u!"=="!_art!" set "_found=1"
            )
        )
        if !_found!==0 (
            set "_UNIQUE_!_unique_count!=!_art!"
            set /a "_unique_count+=1"
        )
    )
)
set /a "_unique_last=_unique_count - 1"

REM For each artifact, group by version, keep best per version
for /L %%u in (0,1,%_unique_last%) do (
    if defined _UNIQUE_%%u (
        set "_art=!_UNIQUE_%%u!"

        REM Collect indices for this artifact
        set "_aidx_count=0"
        for /L %%i in (0,1,!JAR_COUNT!) do (
            if defined JAR_ART_%%i (
                if "!JAR_ART_%%i!"=="!_art!" (
                    set "_AIDX_!_aidx_count!=%%i"
                    set /a "_aidx_count+=1"
                )
            )
        )
        set /a "_aidx_last=_aidx_count - 1"

        REM Collect unique versions for this artifact
        set "_uv_count=0"
        for /L %%a in (0,1,!_aidx_last!) do (
            if defined _AIDX_%%a (
                set "_aidx=!_AIDX_%%a!"
                set "_ver=!JAR_VER_%_aidx%!"
                set "_vfound=0"
                for /L %%v in (0,1,!_uv_count!) do (
                    if defined _UV_%%v (
                        if "!_UV_%%v!"=="!_ver!" set "_vfound=1"
                    )
                )
                if !_vfound!==0 (
                    set "_UV_!_uv_count!=!_ver!"
                    set /a "_uv_count+=1"
                )
            )
        )
        set /a "_uv_last=_uv_count - 1"

        REM For each version, find best index (lowest folder_idx, prefer non-browser-dup)
        set "_rep_count=0"
        for /L %%v in (0,1,!_uv_last!) do (
            if defined _UV_%%v (
                set "_ver=!_UV_%%v!"
                set "_best=-1"
                set "_best_fi=999"
                set "_best_bd=1"

                for /L %%a in (0,1,!_aidx_last!) do (
                    if defined _AIDX_%%a (
                        set "_aidx=!_AIDX_%%a!"
                        if "!JAR_VER_%_aidx%!"=="!_ver!" (
                            set "_fi=!JAR_FIDX_%_aidx%!"
                            set "_bd=!JAR_BD_%_aidx%!"
                            set "_better=0"
                            if !_fi! lss !_best_fi! set "_better=1"
                            if !_fi!==!_best_fi! if !_bd! lss !_best_bd! set "_better=1"
                            if !_better!==1 (
                                if !_best! geq 0 (
                                    echo   SKIP (duplicate^): !JAR_FN_%_best%!  from !JAR_SRCDIR_%_best%!  (keeping !JAR_SRCDIR_%_aidx%!\!JAR_FN_%_aidx%!^)
                                    set /a "TOTAL_SKIP_DUP+=1"
                                )
                                set "_best=!_aidx!"
                                set "_best_fi=!_fi!"
                                set "_best_bd=!_bd!"
                            ) else (
                                echo   SKIP (duplicate^): !JAR_FN_%_aidx%!  from !JAR_SRCDIR_%_aidx%!  (keeping !JAR_SRCDIR_%_best%!\!JAR_FN_%_best%!^)
                                set /a "TOTAL_SKIP_DUP+=1"
                            )
                        )
                    )
                )

                set "_REP_!_rep_count!=!_best!"
                set /a "_rep_count+=1"
            )
        )
        set /a "_rep_last=_rep_count - 1"

        if !_uv_count!==1 (
            REM Only one version -> directly selected
            set "SELECTED_!SELECTED_COUNT!=!_REP_0!"
            set /a "SELECTED_COUNT+=1"
        ) else (
            REM Multiple versions -> Phase 2 conflict
            set "_conf_indices="
            for /L %%r in (0,1,!_rep_last!) do (
                if defined _REP_%%r (
                    if "!_conf_indices!"=="" (
                        set "_conf_indices=!_REP_%%r!"
                    ) else (
                        set "_conf_indices=!_conf_indices! !_REP_%%r!"
                    )
                )
            )
            set "CONFLICT_ART_!CONFLICT_COUNT!=!_art!"
            set "CONFLICT_IDX_!CONFLICT_COUNT!=!_conf_indices!"
            set /a "CONFLICT_COUNT+=1"
        )

        REM Clean up temp vars
        for /L %%a in (0,1,!_aidx_last!) do set "_AIDX_%%a="
        for /L %%v in (0,1,!_uv_last!) do set "_UV_%%v="
        for /L %%r in (0,1,!_rep_last!) do set "_REP_%%r="
    )
)

if %TOTAL_SKIP_DUP%==0 echo   No exact duplicates found.

REM ── Phase 2: Version conflict resolution ───────────────────────────────────
if %CONFLICT_COUNT% gtr 0 (
    echo.
    echo [Phase 2] Version conflicts detected...
    echo.
    echo   +-----------------------------------------------------------+
    echo   ^|           VERSION CONFLICTS SUMMARY                       ^|
    echo   +-----------------------------------------------------------+
    echo.

    REM Sort each conflict group by version (bubble sort)
    set /a "_conf_last=CONFLICT_COUNT - 1"
    for /L %%c in (0,1,!_conf_last!) do (
        if defined CONFLICT_IDX_%%c (
            call :sort_indices_by_version "!CONFLICT_IDX_%%c!"
            set "CONFLICT_IDX_%%c=!_SORTED_RESULT!"
        )
    )

    REM Display
    set "_gn=1"
    for /L %%c in (0,1,!_conf_last!) do (
        if defined CONFLICT_ART_%%c (
            echo   [!_gn!] !CONFLICT_ART_%%c!
            set "_ci=0"
            for %%i in (!CONFLICT_IDX_%%c!) do (
                set "_v=!JAR_VER_%%i!"
                if "!_v!"=="" set "_v=(none)"
                call :print_conflict_line "!_ci!" "v!_v!" "!JAR_SRCDIR_%%i!\!JAR_FN_%%i!"
                set /a "_ci+=1"
            )
            echo.
            set /a "_gn+=1"
        )
    )

    REM Ask for strategy
    echo   Select version resolution strategy:
    echo     [L] Latest version  (default - press Enter^)
    echo     [O] Oldest version
    echo     [A] Ask for each artifact
    echo.
    set /p "_strat=  Strategy [L/O/A]: "
    if "!_strat!"=="" set "_strat=L"

    set "_strategy=LATEST"
    if /i "!_strat!"=="O" set "_strategy=OLDEST"
    if /i "!_strat!"=="A" set "_strategy=ASK_EACH"

    echo.
    echo   Using strategy: !_strategy!
    echo.

    REM Resolve each conflict group
    for /L %%c in (0,1,!_conf_last!) do (
        if defined CONFLICT_ART_%%c (
            set "_art=!CONFLICT_ART_%%c!"

            REM Count items in this conflict group
            set "_gc=0"
            for %%i in (!CONFLICT_IDX_%%c!) do set /a "_gc+=1"
            set /a "_gc_last=_gc - 1"

            REM Build indexed array of this group
            set "_gi=0"
            for %%i in (!CONFLICT_IDX_%%c!) do (
                set "_GI_!_gi!=%%i"
                set /a "_gi+=1"
            )

            if "!_strategy!"=="OLDEST" (
                set "_sel_idx=!_GI_0!"
                echo   -^> !_art!: keeping OLDEST v!JAR_VER_%_sel_idx%!
            ) else if "!_strategy!"=="ASK_EACH" (
                echo   Select for: !_art!
                for /L %%g in (0,1,!_gc_last!) do (
                    if defined _GI_%%g (
                        set "_idx=!_GI_%%g!"
                        echo     %%g: v!JAR_VER_%_idx%!  ^<- !JAR_SRCDIR_%_idx%!\!JAR_FN_%_idx%!
                    )
                )
                set "_choice=-1"
                :ask_choice_loop
                set /p "_choice=  Enter choice [0-!_gc_last!]: "
                if "!_choice!"=="" (
                    echo   Invalid choice. Try again.
                    goto ask_choice_loop
                )
                REM Validate choice
                set "_valid=0"
                for /L %%g in (0,1,!_gc_last!) do (
                    if "!_choice!"=="%%g" set "_valid=1"
                )
                if !_valid!==0 (
                    echo   Invalid choice. Try again.
                    goto ask_choice_loop
                )
                set "_sel_idx=!_GI_%_choice%!"
                echo   -^> Selected: !JAR_CLEAN_%_sel_idx%!
                echo.
            ) else (
                REM LATEST = last item
                set "_sel_idx=!_GI_%_gc_last%!"
                echo   -^> !_art!: keeping LATEST v!JAR_VER_%_sel_idx%!
            )

            set "SELECTED_!SELECTED_COUNT!=!_sel_idx!"
            set /a "SELECTED_COUNT+=1"

            REM Count skipped versions
            for /L %%g in (0,1,!_gc_last!) do (
                if defined _GI_%%g (
                    if "!_GI_%%g!" neq "!_sel_idx!" (
                        set /a "TOTAL_SKIP_VER+=1"
                    )
                )
            )

            REM Clean up
            for /L %%g in (0,1,!_gc_last!) do set "_GI_%%g="
        )
    )
) else (
    echo.
    echo   No version conflicts found.
    echo.
)

REM ── Phase 3: Copy selected JARs ───────────────────────────────────────────
echo.
echo [Phase 3] Copying selected JARs to: %DEST_DIR%
echo.

set /a "_sel_last=SELECTED_COUNT - 1"
for /L %%s in (0,1,%_sel_last%) do (
    if defined SELECTED_%%s (
        set "_idx=!SELECTED_%%s!"
        set "_clean=!JAR_CLEAN_%_idx%!"
        set "_src=!JAR_SRCPATH_%_idx%!"
        set "_sd=!JAR_SRCDIR_%_idx%!"
        copy /y "!_src!" "%DEST_DIR%\!_clean!" >nul 2>&1
        if !errorlevel!==0 (
            call :print_copied_line "!_clean!" "!_sd!"
            set /a "TOTAL_COPIED+=1"
        ) else (
            echo   ERROR copying !_clean! >&2
            set /a "TOTAL_ERRORS+=1"
        )
    )
)

REM ── Summary ────────────────────────────────────────────────────────────────
echo.
echo ===============================================================
echo   Summary
echo ===============================================================
echo   Total JARs scanned:       %TOTAL_SCANNED%
echo   Copied:                   %TOTAL_COPIED%
echo   Skipped (duplicate):      %TOTAL_SKIP_DUP%
echo   Skipped (version):        %TOTAL_SKIP_VER%
echo   Errors:                   %TOTAL_ERRORS%
echo ===============================================================

endlocal
exit /b 0

REM ==========================================================================
REM  Subroutines
REM ==========================================================================

:parse_jar
REM Parse a JAR filename into artifact name and version
REM Args: %1=filename  %2=source_dir  %3=folder_index
REM Stores result in JAR_ART_N, JAR_VER_N, etc.
setlocal EnableDelayedExpansion
set "_fn=%~1"
set "_sd=%~2"
set "_fi=%~3"

REM Strip .jar extension
set "_base=%_fn:.jar=%"

REM Detect and strip browser duplicate suffix " (N)"
set "_is_bd=0"
set "_clean=!_base!"
REM Check for pattern like " (1)", " (2)" at end
echo !_base!| findstr /r ".*[ ]([0-9]*)$" >nul 2>&1
if !errorlevel!==0 (
    set "_is_bd=1"
    REM Remove the " (N)" suffix - find last open paren
    for /L %%p in (0,1,500) do (
        if "!_base:~%%p,2!"==" (" (
            set "_paren_pos=%%p"
        )
    )
    if defined _paren_pos (
        set "_clean=!_base:~0,%_paren_pos%!"
    )
)

set "_clean_fn=!_clean!.jar"

REM Try hyphen-separated parsing
call :try_parse_sep "!_clean!" "-"
if defined _P_NAME (
    set "_art=!_P_NAME!"
    set "_ver=!_P_VER!"
    goto :parse_jar_done
)

REM Try underscore-separated parsing
call :try_parse_sep "!_clean!" "_"
if defined _P_NAME (
    set "_art=!_P_NAME!"
    set "_ver=!_P_VER!"
    goto :parse_jar_done
)

REM Versionless
set "_art=!_clean!"
set "_ver="

:parse_jar_done
REM Store in global arrays
set "_idx=%JAR_COUNT%"
endlocal & (
    set "JAR_ART_%JAR_COUNT%=%_art%"
    set "JAR_VER_%JAR_COUNT%=%_ver%"
    set "JAR_FN_%JAR_COUNT%=%_fn%"
    set "JAR_CLEAN_%JAR_COUNT%=%_clean_fn%"
    set "JAR_SRCPATH_%JAR_COUNT%=%_sd%\%_fn%"
    set "JAR_SRCDIR_%JAR_COUNT%=%_sd%"
    set "JAR_FIDX_%JAR_COUNT%=%_fi%"
    set "JAR_BD_%JAR_COUNT%=%_is_bd%"
    set /a "JAR_COUNT+=1"
)
exit /b 0

:try_parse_sep
REM Try to parse baseName with given separator
REM Args: %1=baseName  %2=separator
REM Sets: _P_NAME, _P_VER (or leaves undefined)
set "_P_NAME="
set "_P_VER="
set "_tbase=%~1"
set "_tsep=%~2"

REM Split into tokens
set "_tc=0"
set "_remain=!_tbase!"

:split_loop
if "!_remain!"=="" goto split_done

REM Find next separator
set "_found_sep=0"
set "_tok="
for /L %%p in (0,1,500) do (
    if !_found_sep!==0 (
        if "!_remain:~%%p,1!"=="%_tsep%" (
            set "_tok=!_remain:~0,%%p!"
            set /a "_next=%%p + 1"
            set "_remain=!_remain:~%_next%!"
            set "_found_sep=1"
        )
        if "!_remain:~%%p,1!"=="" (
            set "_tok=!_remain!"
            set "_remain="
            set "_found_sep=1"
        )
    )
)

set "_TOK_!_tc!=!_tok!"
set /a "_tc+=1"
goto split_loop

:split_done
set /a "_tc_last=_tc - 1"

if !_tc! lss 2 exit /b 1

REM Find first token (index >= 1) that looks like version start
set "_vi=-1"
for /L %%t in (1,1,!_tc_last!) do (
    if !_vi!==-1 (
        if defined _TOK_%%t (
            call :is_ver_start "!_TOK_%%t!"
            if !errorlevel!==0 set "_vi=%%t"
        )
    )
)

if !_vi!==-1 (
    REM Clean up tokens
    for /L %%t in (0,1,!_tc_last!) do set "_TOK_%%t="
    exit /b 1
)

REM Build artifact name
set "_name="
for /L %%t in (0,1,!_tc_last!) do (
    if %%t lss !_vi! (
        if "!_name!"=="" (
            set "_name=!_TOK_%%t!"
        ) else (
            set "_name=!_name!%_tsep%!_TOK_%%t!"
        )
    )
)

REM Build version from remaining tokens
set "_ver=!_TOK_%_vi%!"
set /a "_vnext=_vi + 1"
for /L %%t in (!_vnext!,1,!_tc_last!) do (
    if defined _TOK_%%t (
        call :is_ver_qual "!_TOK_%%t!"
        if !errorlevel!==0 (
            set "_ver=!_ver!-!_TOK_%%t!"
        )
    )
)

set "_P_NAME=!_name!"
set "_P_VER=!_ver!"

REM Clean up tokens
for /L %%t in (0,1,!_tc_last!) do set "_TOK_%%t="
exit /b 0

:is_ver_start
REM Check if token looks like a version start
REM Returns errorlevel 0 if yes, 1 if no
set "_ivs=%~1"
REM Multi-segment: starts with digit, contains a dot
echo !_ivs!| findstr /r "^[0-9][0-9]*\." >nul 2>&1
if !errorlevel!==0 exit /b 0
REM Date-based: 4+ digits only
echo !_ivs!| findstr /r "^[0-9][0-9][0-9][0-9][0-9]*$" >nul 2>&1
if !errorlevel!==0 exit /b 0
exit /b 1

:is_ver_qual
REM Check if token is a version qualifier
set "_ivq=%~1"
set "_ivq_low=!_ivq!"
REM Convert to lowercase
for %%a in (a b c d e f g h i j k l m n o p q r s t u v w x y z) do (
    set "_ivq_low=!_ivq_low:%%a=%%a!"
)

REM Check known qualifiers
for %%q in (snapshot final release ga incubating) do (
    if "!_ivq_low!"=="%%q" exit /b 0
)
REM RC, CR, M, Alpha, Beta, SP, build, r with optional digits
echo !_ivq_low!| findstr /r "^rc[0-9]*$ ^cr[0-9]*$ ^m[0-9][0-9]*$ ^alpha[0-9]*$ ^beta[0-9]*$ ^sp[0-9][0-9]*$ ^build[0-9]*$ ^r[0-9][0-9]*$" >nul 2>&1
if !errorlevel!==0 exit /b 0
REM OSGi: v followed by digits
echo !_ivq_low!| findstr /r "^v[0-9]" >nul 2>&1
if !errorlevel!==0 exit /b 0
REM Pure numeric
echo !_ivq!| findstr /r "^[0-9][0-9]*$" >nul 2>&1
if !errorlevel!==0 exit /b 0
REM Date-like
echo !_ivq!| findstr /r "^[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]" >nul 2>&1
if !errorlevel!==0 exit /b 0
exit /b 1

:sort_indices_by_version
REM Bubble sort space-separated indices by JAR version
REM Args: %1=space-separated indices
REM Sets: _SORTED_RESULT
set "_SORTED_RESULT=%~1"

REM Convert to indexed array
set "_sc=0"
for %%i in (!_SORTED_RESULT!) do (
    set "_SI_!_sc!=%%i"
    set /a "_sc+=1"
)
set /a "_sc_last=_sc - 1"

REM Bubble sort
for /L %%x in (0,1,!_sc_last!) do (
    set /a "_inner_last=_sc_last - %%x - 1"
    if !_inner_last! geq 0 (
        for /L %%y in (0,1,!_inner_last!) do (
            set /a "_y1=%%y + 1"
            set "_ia=!_SI_%%y!"
            set "_ib=!_SI_%_y1%!"
            set "_va=!JAR_VER_%_ia%!"
            set "_vb=!JAR_VER_%_ib%!"
            call :compare_ver "!_va!" "!_vb!"
            if !_CMP_RESULT! gtr 0 (
                set "_tmp=!_SI_%%y!"
                set "_SI_%%y=!_SI_%_y1%!"
                set "_SI_%_y1%=!_tmp!"
            )
        )
    )
)

REM Rebuild result
set "_SORTED_RESULT="
for /L %%i in (0,1,!_sc_last!) do (
    if "!_SORTED_RESULT!"=="" (
        set "_SORTED_RESULT=!_SI_%%i!"
    ) else (
        set "_SORTED_RESULT=!_SORTED_RESULT! !_SI_%%i!"
    )
)

REM Clean up
for /L %%i in (0,1,!_sc_last!) do set "_SI_%%i="
exit /b 0

:compare_ver
REM Compare two version strings
REM Args: %1=v1  %2=v2
REM Sets: _CMP_RESULT (-1, 0, or 1)
set "_CMP_RESULT=0"
set "_cv1=%~1"
set "_cv2=%~2"

if "!_cv1!"=="!_cv2!" (
    set "_CMP_RESULT=0"
    exit /b 0
)

REM Split v1 on . and -
set "_vc1=0"
set "_vr1=!_cv1!"
:cv1_split
if "!_vr1!"=="" goto cv1_split_done
set "_vfound1=0"
for /L %%p in (0,1,200) do (
    if !_vfound1!==0 (
        set "_vc=!_vr1:~%%p,1!"
        if "!_vc!"=="." (
            set "_VS1_!_vc1!=!_vr1:~0,%%p!"
            set /a "_vn=%%p + 1"
            set "_vr1=!_vr1:~%_vn%!"
            set /a "_vc1+=1"
            set "_vfound1=1"
        ) else if "!_vc!"=="-" (
            set "_VS1_!_vc1!=!_vr1:~0,%%p!"
            set /a "_vn=%%p + 1"
            set "_vr1=!_vr1:~%_vn%!"
            set /a "_vc1+=1"
            set "_vfound1=1"
        ) else if "!_vc!"=="" (
            set "_VS1_!_vc1!=!_vr1!"
            set "_vr1="
            set /a "_vc1+=1"
            set "_vfound1=1"
        )
    )
)
goto cv1_split

:cv1_split_done

REM Split v2
set "_vc2=0"
set "_vr2=!_cv2!"
:cv2_split
if "!_vr2!"=="" goto cv2_split_done
set "_vfound2=0"
for /L %%p in (0,1,200) do (
    if !_vfound2!==0 (
        set "_vc=!_vr2:~%%p,1!"
        if "!_vc!"=="." (
            set "_VS2_!_vc2!=!_vr2:~0,%%p!"
            set /a "_vn=%%p + 1"
            set "_vr2=!_vr2:~%_vn%!"
            set /a "_vc2+=1"
            set "_vfound2=1"
        ) else if "!_vc!"=="-" (
            set "_VS2_!_vc2!=!_vr2:~0,%%p!"
            set /a "_vn=%%p + 1"
            set "_vr2=!_vr2:~%_vn%!"
            set /a "_vc2+=1"
            set "_vfound2=1"
        ) else if "!_vc!"=="" (
            set "_VS2_!_vc2!=!_vr2!"
            set "_vr2="
            set /a "_vc2+=1"
            set "_vfound2=1"
        )
    )
)
goto cv2_split

:cv2_split_done

REM Compare segments
set "_max_vc=!_vc1!"
if !_vc2! gtr !_max_vc! set "_max_vc=!_vc2!"
set /a "_max_vc_last=_max_vc - 1"

for /L %%i in (0,1,!_max_vc_last!) do (
    if !_CMP_RESULT!==0 (
        set "_s1="
        set "_s2="
        if %%i lss !_vc1! set "_s1=!_VS1_%%i!"
        if %%i lss !_vc2! set "_s2=!_VS2_%%i!"

        REM Check if numeric
        set "_s1n=0"
        set "_s2n=0"
        if defined _s1 (
            echo !_s1!| findstr /r "^[0-9][0-9]*$" >nul 2>&1
            if !errorlevel!==0 set "_s1n=1"
        )
        if defined _s2 (
            echo !_s2!| findstr /r "^[0-9][0-9]*$" >nul 2>&1
            if !errorlevel!==0 set "_s2n=1"
        )

        REM Handle missing segments
        if not defined _s1 (
            if !_s2n!==1 (
                set "_CMP_RESULT=-1"
            ) else (
                set "_CMP_RESULT=-1"
            )
        ) else if not defined _s2 (
            if !_s1n!==1 (
                set "_CMP_RESULT=1"
            ) else (
                set "_CMP_RESULT=1"
            )
        ) else if !_s1n!==1 if !_s2n!==1 (
            REM Both numeric
            if !_s1! lss !_s2! set "_CMP_RESULT=-1"
            if !_s1! gtr !_s2! set "_CMP_RESULT=1"
        ) else if !_s1n!==1 (
            set "_CMP_RESULT=1"
        ) else if !_s2n!==1 (
            set "_CMP_RESULT=-1"
        ) else (
            REM Both non-numeric - simple string compare
            if "!_s1!" lss "!_s2!" set "_CMP_RESULT=-1"
            if "!_s1!" gtr "!_s2!" set "_CMP_RESULT=1"
        )
    )
)

REM Clean up
for /L %%i in (0,1,!_max_vc_last!) do (
    set "_VS1_%%i="
    set "_VS2_%%i="
)
exit /b 0

:print_jar_line
REM Print a formatted JAR detail line
set "_pj_art=%~1"
set "_pj_ver=%~2"
set "_pj_src=%~3"
echo   %_pj_art%                                         %_pj_ver%                                 %_pj_src%
exit /b 0

:print_conflict_line
REM Print a formatted conflict line
set "_pcl_i=%~1"
set "_pcl_v=%~2"
set "_pcl_s=%~3"
echo       %_pcl_i%: %_pcl_v%  ^<- %_pcl_s%
exit /b 0

:print_copied_line
set "_pcop_n=%~1"
set "_pcop_s=%~2"
echo   COPIED: %_pcop_n%  ^<- %_pcop_s%
exit /b 0
