<#
============================================================================
 make_release.ps1 - build the distributable zip
============================================================================
   powershell -ExecutionPolicy Bypass -File tools\make_release.ps1

 Writes ..\Anonymization_<version>.zip beside the project folder. The
 version is OP's engine's (c_version in op/sql/30_install_engine.sql) unless
 -Version gives another; EPF's (epf/sql/30_install_engine.sql) is printed
 with it. The zip holds both tools: OP, and EPF, which runs after OP on the
 same copy.

 One zip serves Windows and Linux. Each entry carries Unix permissions -
 rwxr-xr-x for a shell script, rw-r--r-- for the rest - and the archive says
 it was made on Unix, so that unzip on Linux applies them and
 op/run_op_anonymization.sh and epf/run_epf_anonymization.sh can be run as
 they come out. Windows tools ignore both.

 The contents are an EXPLICIT INCLUDE LIST, never a copy-with-exclusions.
 A release that ships a file nobody meant to ship is the failure worth
 designing against, and an allow-list fails closed: a new file is absent
 from the zip until someone adds it here, which is a visible mistake. An
 exclude-list fails open, which is a silent one.

 Each guide in docs/ ships as .md and as .html, and as .docx when docs/
 has one: the .docx copies are made outside this repository, so a guide
 without one ships without it. The .html must be what tools\build_docs.ps1
 writes from the .md today; the build stops while one is behind.

 Deliberately absent, and why:

   config/anonymization.ini       the filled-in files - real database name,
   config/anonymization_epf.ini   possibly a real password. The templates
                                  ship instead.
   op/logs/, epf/logs/            run folders: database names, row counts,
                                  anything the database wrote to stderr
   epf/sql/run_*.sql and the      EPF's earlier version, kept in the
   other epf/sql/*.sql outside    repository for reference until the tests
   10 to 66; epf/reference op     are done: a run installs 10 to 66 and
   wrapper script/                sends sql/run/, nothing else
   epf/*.md other than README.md  maintainers' notes
   unofficial docs/               maintainers' working notes
   tests/manual/epf_diagnostics.sql  a one-off investigation of EPF
   tests/regression/              the regression suite: it needs a
                                  disposable database container
   tools/build_docs.ps1 and       maintainer tool: writes the .html guides
   tools/doc_template/            from the .md
   tools/make_release.ps1         this file
============================================================================
#>

[CmdletBinding()]
param(
   [string] $OutDir,
   [string] $Version
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 leaves $PSScriptRoot empty inside a param() default,
# so the defaults are settled here instead.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Resolve-Path (Join-Path $here '..')
if (-not $OutDir)  { $OutDir  = (Resolve-Path (Join-Path $here '..\..')).Path }
# The version of an engine: c_version in <tool>/sql/30_install_engine.sql.
function Get-EngineVersion {
   param([string]$Tool)
   $engine = Get-Content -LiteralPath (Join-Path $root ($Tool + '\sql\30_install_engine.sql'))
   $match = $engine | Select-String -Pattern "c_version\s+CONSTANT\s+VARCHAR2\(\d+\)\s*:=\s*'([^']+)'" | Select-Object -First 1
   if ($null -eq $match) { throw ('The engine version (c_version) was not found in ' + $Tool + '/sql/30_install_engine.sql.') }
   return $match.Matches[0].Groups[1].Value
}
$opVersion  = Get-EngineVersion 'op'
$epfVersion = Get-EngineVersion 'epf'
if (-not $Version) { $Version = $opVersion }

# ---------------------------------------------------------------- contents --
# Paths are relative to Anonymization\ and may name a file or a directory.
$include = @(
   'README.md',

   # the guides of OP and of EPF, each as .md and as .html (epf/README.md is
   # EPF's short reference); their .docx are in $optional below
   'docs/OP_Anonymization_User_Guide.md',
   'docs/OP_Anonymization_User_Guide.html',
   'docs/OP_Anonymization_Technical_Guide.md',
   'docs/OP_Anonymization_Technical_Guide.html',
   'docs/EPF_Anonymization_User_Guide.md',
   'docs/EPF_Anonymization_User_Guide.html',
   'docs/EPF_Anonymization_Technical_Guide.md',
   'docs/EPF_Anonymization_Technical_Guide.html',

   # settings and coverage - the templates, never the filled-in files
   'config/anonymization.template.ini',
   'config/inventory_op.csv',
   'config/inventory_op_custom.csv',
   'config/anonymization_epf.template.ini',
   'config/inventory_epf.csv',

   # the run itself: the launchers, the wrapper - PowerShell on Windows, bash
   # and awk on Linux - and the SQL they send
   'op/run_op_anonymization.bat',
   'op/run_op_anonymization.sh',
   'op/lib/anon.ps1',
   'op/lib/anon_screen.ps1',
   'op/lib/anon_html.ps1',
   'op/lib/anon.sh',
   'op/lib/anon_screen.sh',
   'op/lib/anon_results.awk',
   'op/lib/anon_end.awk',
   'op/lib/anon_html.awk',
   'op/sql/00_run_op_anonymization.sql',
   'op/sql/10_create_metadata_schema.sql',
   'op/sql/21_validate_inventory.sql',
   'op/sql/30_install_engine.sql',
   'op/sql/run/session.sql',
   'op/sql/run/tablespaces.sql',
   'op/sql/run/engine.sql',
   'op/sql/run/inventory.sql',
   'op/sql/run/start.sql',
   'op/sql/run/plan.sql',
   'op/sql/run/tune.sql',
   'op/sql/run/count.sql',
   'op/sql/run/record.sql',
   'op/sql/run/apply.sql',
   'op/sql/run/finish.sql',
   'op/sql/run/poll.sql',
   'op/sql/run/stop.sql',
   'op/sql/run/status.sql',
   'op/sql/run/results.sql',
   'op/sql/run/recover.sql',
   'op/verify/verify_op_coverage.sql',

   # EPF (OPPAYMENTS), run after OP on the same copy: its launchers, its
   # wrapper, the scripts every run installs (10 to 66), the entry scripts it
   # sends and its verifier - never the earlier version's scripts beside them
   'epf/README.md',
   'epf/run_epf_anonymization.bat',
   'epf/run_epf_anonymization.sh',
   'epf/lib/epf.ps1',
   'epf/lib/epf_screen.ps1',
   'epf/lib/epf_html.ps1',
   'epf/lib/epf.sh',
   'epf/lib/epf_screen.sh',
   'epf/lib/epf_results.awk',
   'epf/lib/epf_end.awk',
   'epf/lib/epf_html.awk',
   'epf/sql/10_create_metadata_schema.sql',
   'epf/sql/20_load_a3_inventory.sql',
   'epf/sql/30_install_engine.sql',
   'epf/sql/40_install_a3_synthetic.sql',
   'epf/sql/50_install_e2b_codes.sql',
   'epf/sql/55_install_e2b_bic.sql',
   'epf/sql/60_install_e2c_refs.sql',
   'epf/sql/62_install_e2c_keyvalue.sql',
   'epf/sql/63_install_e2d_nullout.sql',
   'epf/sql/64_install_e2d_labels.sql',
   'epf/sql/65_install_e2d_text.sql',
   'epf/sql/66_install_e2e.sql',
   'epf/sql/run/session.sql',
   'epf/sql/run/tablespaces.sql',
   'epf/sql/run/engine.sql',
   'epf/sql/run/inventory.sql',
   'epf/sql/run/start.sql',
   'epf/sql/run/plan.sql',
   'epf/sql/run/tune.sql',
   'epf/sql/run/count.sql',
   'epf/sql/run/apply.sql',
   'epf/sql/run/finish.sql',
   'epf/sql/run/poll.sql',
   'epf/sql/run/stop.sql',
   'epf/sql/run/status.sql',
   'epf/sql/run/results.sql',
   'epf/sql/run/recover.sql',
   'epf/sql/run/cleanup.sql',
   'epf/verify/verify_epf_coverage.sql',

   # optional analysis - see tools/README.md before sharing their output
   'tools/README.md',
   'tools/generate_coverage_doc.sql',
   'tools/analyze_flag_impact.sql',
   'tools/scan_for_leaks.sql',

   # ad-hoc helpers the guides refer to
   'tests/README.md',
   'tests/manual/monitor_op_progress.sql',
   'tests/manual/row_counts.sql',
   'tests/manual/check_tables_exist.sql',
   'tests/manual/check_locks.sql',
   'tests/manual/inspect_code_map.sql',
   'tests/manual/typed_identity_diagnostics.sql',
   'tests/manual/left_for_review.sql',
   'tests/manual/epf_untranslated_codes.sql',
   'tests/manual/epf_left_for_review.sql'
)

# Shipped when docs\ has them, and left out without an error when it has
# not: the .docx copies of the guides are made outside this repository.
$optional = @(
   'docs/OP_Anonymization_User_Guide.docx',
   'docs/OP_Anonymization_Technical_Guide.docx',
   'docs/EPF_Anonymization_User_Guide.docx',
   'docs/EPF_Anonymization_Technical_Guide.docx'
)

# ------------------------------------------------------------------- guides --
# A page behind its .md would ship the last version's text.
$global:LASTEXITCODE = 0
$pages = & (Join-Path $here 'build_docs.ps1') -Check
if ($LASTEXITCODE -ne 0) {
   throw ("A guide's .html is behind its .md. Run tools\build_docs.ps1, then this again:`n" +
          ($pages -join "`n"))
}

# ------------------------------------------------------------------ staging --
$stage = Join-Path ([System.IO.Path]::GetTempPath()) ("anonrel_" + [guid]::NewGuid().ToString('N'))
$top   = Join-Path $stage 'Anonymization'
New-Item -ItemType Directory -Path $top -Force | Out-Null

$missing = @()
$docx    = 0
foreach ($rel in ($include + $optional)) {
   $src = Join-Path $root ($rel -replace '/', '\')
   if (-not (Test-Path -LiteralPath $src)) {
      if ($optional -notcontains $rel) { $missing += $rel }
      continue
   }
   if ($optional -contains $rel) { $docx++ }
   $dst = Join-Path $top ($rel -replace '/', '\')
   New-Item -ItemType Directory -Path (Split-Path $dst) -Force | Out-Null
   Copy-Item -LiteralPath $src -Destination $dst -Force
}

if ($missing.Count) {
   Remove-Item -LiteralPath $stage -Recurse -Force
   throw ("Missing from the working tree, so the release would be incomplete:`n  " +
          ($missing -join "`n  "))
}

# op\logs and epf\logs are created by the first run, but shipping them empty
# makes the layout obvious.
foreach ($logs in @('op\logs', 'epf\logs')) {
   New-Item -ItemType Directory -Path (Join-Path $top $logs) -Force | Out-Null
   Set-Content -LiteralPath (Join-Path $top ($logs + '\.keep')) -Encoding utf8 -Value @(
      'Each run writes its folder here: report.html, report.txt, console.log and the rest.'
   )
}

# ------------------------------------------------------------------- verify --
# Cheap belt-and-braces: nothing in the staged tree should look like the live
# configuration or a captured run.
$suspect = Get-ChildItem -LiteralPath $top -Recurse -File -Force |
           Where-Object { $_.Name -in 'anonymization.ini', 'anonymization_epf.ini' -or $_.Extension -in '.log', '.txt' } |
           Where-Object { $_.Name -ne '.keep' }
if ($suspect) {
   Remove-Item -LiteralPath $stage -Recurse -Force
   throw ("Refusing to package - these should not be in a release:`n  " +
          (($suspect | ForEach-Object FullName) -join "`n  "))
}

# ---------------------------------------------------------------- packaging --
$zip = Join-Path (Resolve-Path $OutDir) ("Anonymization_$Version.zip")
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
if ($null -eq [System.IO.Compression.ZipArchiveEntry].GetProperty('ExternalAttributes')) {
   Remove-Item -LiteralPath $stage -Recurse -Force
   throw 'Writing Unix permissions into the zip needs .NET Framework 4.7.2 or later.'
}

# Entries are added one at a time with explicit forward slashes. Neither
# CreateFromDirectory nor Compress-Archive can be trusted here: on .NET
# Framework they write entry names with a backslash separator, which the ZIP
# spec does not allow. Windows tools cope; macOS and Linux may not, and a
# release that only unpacks on the machine that built it is not a release.
$archive = [System.IO.Compression.ZipFile]::Open($zip, 'Create')
try {
   foreach ($f in Get-ChildItem -LiteralPath $stage -Recurse -File | Sort-Object FullName) {
      $name = $f.FullName.Substring($stage.Length).TrimStart('\') -replace '\\', '/'
      $entry = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
         $archive, $f.FullName, $name,
         [System.IO.Compression.CompressionLevel]::Optimal)
      # A regular file (0100000) and its permissions, in the upper 16 bits.
      $mode = 0x81A4                                          # rw-r--r--
      if ($f.Extension -eq '.sh') { $mode = 0x81ED }          # rwxr-xr-x
      $entry.ExternalAttributes = $mode -shl 16
   }
} finally {
   $archive.Dispose()
}

# .NET records every entry as made on Windows, and unzip ignores the
# permissions of such an entry: each central directory entry is marked as
# made on Unix (the upper byte of "version made by" set to 3).
$bytes = [System.IO.File]::ReadAllBytes($zip)
$end = $bytes.Length - 22                    # the end record; the zip has no comment
if ([BitConverter]::ToUInt32($bytes, $end) -ne 0x06054b50) { throw "No end of central directory in $zip." }
$entries = [BitConverter]::ToUInt16($bytes, $end + 10)
$at = [int][BitConverter]::ToUInt32($bytes, $end + 16)
for ($i = 0; $i -lt $entries; $i++) {
   if ([BitConverter]::ToUInt32($bytes, $at) -ne 0x02014b50) { throw "Unexpected central directory in $zip." }
   $bytes[$at + 5] = 3
   $at += 46 + [BitConverter]::ToUInt16($bytes, $at + 28) + [BitConverter]::ToUInt16($bytes, $at + 30) +
          [BitConverter]::ToUInt16($bytes, $at + 32)
}
[System.IO.File]::WriteAllBytes($zip, $bytes)

Remove-Item -LiteralPath $stage -Recurse -Force

$size = [math]::Round((Get-Item -LiteralPath $zip).Length / 1KB)
Write-Output ""
Write-Output ("  {0}" -f $zip)
Write-Output ("  OP {0}, EPF {1}: {2} files, {3} KB" -f $opVersion, $epfVersion, $entries, $size)
Write-Output ("  Guides as .md and .html; as .docx: {0} of {1}" -f $docx, $optional.Count)
Write-Output ""
