<#
============================================================================
 build_docs.ps1 - write the .html page of each guide in docs/
============================================================================
   powershell -ExecutionPolicy Bypass -File tools\build_docs.ps1
   powershell -ExecutionPolicy Bypass -File tools\build_docs.ps1 -Check

 The .md guides are the source. Each docs\<name>.html is written from its
 .md into the page of tools\doc_template\page.html: the Finastra brand bar,
 the contents on the left, a section for each ## heading and a card that
 folds for each ### heading. Edit the .md, never the .html, then run this
 again.

 -Check writes nothing. It names each .html that is missing or is not what
 its .md gives, and then ends with exit code 1. make_release.ps1 runs it
 and refuses to package a guide whose .html is behind its .md.

 It reads the Markdown the guides use, and nothing more:
   - # for the title, then the lines up to the first rule or ## heading as
     the introduction;
   - ## and ### headings (#### becomes a heading inside its card);
   - paragraphs, fenced code, pipe tables, block quotes, rules;
   - lists and checklists, one level;
   - within a line: `code`, **bold**, *italic*, [links](#anchor) and
     \-escapes.
 Anchors are made as GitHub makes them, so the links of the .md work in
 the page. The page is ASCII: any other character becomes an entity.

 Not shipped: make_release.ps1 leaves this file and tools\doc_template\
 out of the release.
============================================================================
#>

[CmdletBinding()]
param(
   [switch] $Check
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$root     = (Resolve-Path (Join-Path $here '..')).Path
$docsDir  = Join-Path $root 'docs'
$template = Join-Path $here 'doc_template'

# Private-use characters stand for code spans and escaped characters while
# the rest of a line is read; none of them is left in a page.
$PH_CODE = [string][char]0xE000
$PH_ESC  = [string][char]0xE001
$PH_END  = [string][char]0xE002

$RX_FENCE     = '^\s*```\s*([A-Za-z0-9_+-]*)\s*$'
$RX_FENCE_END = '^\s*```\s*$'
$RX_HEADING   = '^(#{1,6})\s+(.+?)\s*$'
$RX_RULE      = '^\s*([-*_])(\s*\1){2,}\s*$'
$RX_QUOTE     = '^\s*>'
$RX_ITEM      = '^(\s*)([-*]|(\d+)\.)\s+(.*)$'
$RX_TABLE_SEP = '^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$'
$RX_PUNCT     = '\\([!-/:-@\[-`{-~])'
$RX_EM        = '(?<![*\w])\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?![*\w])'

# ------------------------------------------------------------------- text --
function ConvertTo-HtmlText {
   param([string] $Text, [switch] $Quotes)
   $t = $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
   if ($Quotes) { $t = $t.Replace('"', '&quot;') }
   return $t
}

# Every character outside ASCII as a numeric entity.
function ConvertTo-Ascii {
   param([string] $Text)
   if ($Text -notmatch '[^\x00-\x7F]') { return $Text }
   $sb = New-Object System.Text.StringBuilder
   for ($i = 0; $i -lt $Text.Length; $i++) {
      $c = $Text[$i]
      if ([int]$c -lt 128) { [void]$sb.Append($c); continue }
      if ([char]::IsHighSurrogate($c) -and $i + 1 -lt $Text.Length) {
         [void]$sb.Append('&#' + [char]::ConvertToUtf32($c, $Text[$i + 1]) + ';')
         $i++
         continue
      }
      [void]$sb.Append('&#' + [int]$c + ';')
   }
   return $sb.ToString()
}

# One line of Markdown, or a paragraph joined into one, as HTML.
function ConvertFrom-MarkdownInline {
   param([string] $Text)
   $codes = New-Object 'System.Collections.Generic.List[string]'
   # Code spans first: nothing inside them is markup.
   $t = [regex]::Replace($Text, '(`+)(.+?)\1(?!`)', {
      param($m)
      $codes.Add('<code>' + (ConvertTo-HtmlText $m.Groups[2].Value) + '</code>')
      return $PH_CODE + ($codes.Count - 1) + $PH_END
   })
   $t = [regex]::Replace($t, $RX_PUNCT, {
      param($m)
      return $PH_ESC + [int][char]$m.Groups[1].Value + $PH_END
   })
   $t = ConvertTo-HtmlText $t
   $t = [regex]::Replace($t, '\[([^\]]+)\]\(([^)\s]+)\)', '<a href="$2">$1</a>')
   $t = [regex]::Replace($t, '\*\*(?=\S)(.+?)(?<=\S)\*\*', '<strong>$1</strong>')
   $t = [regex]::Replace($t, $RX_EM, '<em>$1</em>')
   $t = [regex]::Replace($t, $PH_ESC + '(\d+)' + $PH_END, {
      param($m)
      return (ConvertTo-HtmlText ([string][char][int]$m.Groups[1].Value))
   })
   $t = [regex]::Replace($t, $PH_CODE + '(\d+)' + $PH_END, {
      param($m)
      return $codes[[int]$m.Groups[1].Value]
   })
   return $t
}

# A heading's text without its markup: for the contents and the anchor.
function ConvertTo-PlainText {
   param([string] $Text)
   $t = [regex]::Replace($Text, '\[([^\]]+)\]\([^)]*\)', '$1')
   $t = $t.Replace('`', '').Replace('**', '')
   $t = [regex]::Replace($t, $RX_EM, '$1')
   return [regex]::Replace($t, $RX_PUNCT, '$1')
}

# The anchor GitHub gives a heading: lower case, punctuation dropped, spaces
# as hyphens, and -1, -2... after a repeat.
function New-Anchor {
   param([string] $Plain, [hashtable] $Taken)
   $base = [regex]::Replace($Plain.ToLowerInvariant(), '[^\p{L}\p{M}\p{N}\p{Pc} -]', '').Replace(' ', '-')
   $id = $base
   $n = 0
   while ($Taken.ContainsKey($id)) { $n++; $id = $base + '-' + $n }
   $Taken[$id] = $true
   return $id
}

# ----------------------------------------------------------------- blocks --
function New-HtmlBlock {
   param([string] $Html)
   return [pscustomobject]@{ Kind = 'html'; Level = 0; Text = ''; Plain = ''; Id = ''; Html = $Html }
}

function Test-TableStart {
   param([string[]] $Lines, [int] $At)
   if ($Lines[$At] -notmatch '^\s*\|' -or $At + 1 -ge $Lines.Count) { return $false }
   return ($Lines[$At + 1] -match $RX_TABLE_SEP -and $Lines[$At + 1].Contains('-'))
}

function Test-BlockStart {
   param([string[]] $Lines, [int] $At)
   $l = $Lines[$At]
   return ($l -match $RX_FENCE -or $l -match $RX_HEADING -or $l -match $RX_RULE -or
           $l -match $RX_QUOTE -or $l -match $RX_ITEM -or (Test-TableStart $Lines $At))
}

function Format-Code {
   param([string] $Lang, [string[]] $Body)
   $label = switch ($Lang.ToLowerInvariant()) {
      ''           { 'Command / Output' }
      'text'       { 'Command / Output' }
      'bash'       { 'Bash' }
      'sh'         { 'Bash' }
      'batch'      { 'Batch' }
      'bat'        { 'Batch' }
      'cmd'        { 'Batch' }
      'powershell' { 'PowerShell' }
      'ps1'        { 'PowerShell' }
      default      { $Lang.ToUpperInvariant() }
   }
   return ('<div class="code">' + "`n" +
           '  <div class="code-head"><span>' + $label + '</span><button class="copy" type="button">Copy</button></div>' + "`n" +
           '  <pre><code>' + (ConvertTo-HtmlText ($Body -join "`n")) + '</code></pre>' + "`n" +
           '</div>')
}

function Split-TableRow {
   param([string] $Row)
   $r = $Row.Trim()
   if ($r.StartsWith('|')) { $r = $r.Substring(1) }
   if ($r.EndsWith('|') -and -not $r.EndsWith('\|')) { $r = $r.Substring(0, $r.Length - 1) }
   $cells = @([regex]::Split($r, '(?<!\\)\|') | ForEach-Object { $_.Trim().Replace('\|', '|') })
   return ,$cells
}

# The first row is the head; a head of empty cells is left out.
function Format-Table {
   param([string[]] $Rows)
   $head = Split-TableRow $Rows[0]
   $sb = New-Object System.Text.StringBuilder
   [void]$sb.Append('<div class="table-wrap">' + "`n" + '  <table>' + "`n")
   if (@($head | Where-Object { $_ -ne '' }).Count -gt 0) {
      [void]$sb.Append('    <thead>' + "`n" + '      <tr>')
      foreach ($cell in $head) { [void]$sb.Append('<th>' + (ConvertFrom-MarkdownInline $cell) + '</th>') }
      [void]$sb.Append('</tr>' + "`n" + '    </thead>' + "`n")
   }
   [void]$sb.Append('    <tbody>' + "`n")
   for ($r = 1; $r -lt $Rows.Count; $r++) {
      $cells = Split-TableRow $Rows[$r]
      [void]$sb.Append('          <tr>')
      for ($c = 0; $c -lt $head.Count; $c++) {
         $v = ''
         if ($c -lt $cells.Count) { $v = $cells[$c] }
         [void]$sb.Append('<td>' + (ConvertFrom-MarkdownInline $v) + '</td>')
      }
      [void]$sb.Append('</tr>' + "`n")
   }
   [void]$sb.Append('    </tbody>' + "`n" + '  </table>' + "`n" + '</div>')
   return $sb.ToString()
}

# A checklist item ("- [ ] ...") shows a box instead of a bullet.
function Format-List {
   param([bool] $Ordered, [int] $Start, $Items)
   $tag = 'ul'
   if ($Ordered) { $tag = 'ol' }
   $open = '<' + $tag + '>'
   if ($Ordered -and $Start -ne 1) { $open = '<ol start="' + $Start + '">' }
   $sb = New-Object System.Text.StringBuilder
   [void]$sb.Append($open + "`n")
   foreach ($item in $Items) {
      $text = $item -join ' '
      $task = [regex]::Match($text, '^\[([ xX])\]\s+(.*)$')
      if ($task.Success) {
         $box = '&#9744;'
         if ($task.Groups[1].Value -ne ' ') { $box = '&#9745;' }
         [void]$sb.Append('  <li class="callout-li">' + $box + ' ' + (ConvertFrom-MarkdownInline $task.Groups[2].Value) + '</li>' + "`n")
      } else {
         [void]$sb.Append('  <li>' + (ConvertFrom-MarkdownInline $text) + '</li>' + "`n")
      }
   }
   [void]$sb.Append('</' + $tag + '>')
   return $sb.ToString()
}

# A block quote is a callout; a heading in it is the callout's title.
function Format-Callout {
   param($Blocks)
   $parts = New-Object 'System.Collections.Generic.List[string]'
   foreach ($b in $Blocks) {
      if ($b.Kind -eq 'h') {
         $tag = 'h' + [Math]::Max(3, [Math]::Min(4, $b.Level))
         $parts.Add('<' + $tag + ' id="' + $b.Id + '">' + (ConvertFrom-MarkdownInline $b.Text) + '</' + $tag + '>')
      } else {
         $parts.Add($b.Html)
      }
   }
   return ('<div class="callout">' + "`n" + ($parts -join "`n") + "`n" + '</div>')
}

# The lines, as a list of blocks: headings as they are, the rest as HTML.
function Read-Blocks {
   param([string[]] $Lines, [hashtable] $Taken)
   $blocks = New-Object 'System.Collections.Generic.List[object]'
   $n = $Lines.Count
   $i = 0
   while ($i -lt $n) {
      $line = $Lines[$i]
      if ($line -match '^\s*$') { $i++; continue }

      $fence = [regex]::Match($line, $RX_FENCE)
      if ($fence.Success) {
         $body = New-Object 'System.Collections.Generic.List[string]'
         $i++
         while ($i -lt $n -and $Lines[$i] -notmatch $RX_FENCE_END) { $body.Add($Lines[$i]); $i++ }
         $i++
         $blocks.Add((New-HtmlBlock (Format-Code $fence.Groups[1].Value $body.ToArray())))
         continue
      }

      if ($line -match $RX_RULE) { $i++; continue }

      $heading = [regex]::Match($line, $RX_HEADING)
      if ($heading.Success) {
         $text  = $heading.Groups[2].Value
         $plain = ConvertTo-PlainText $text
         $blocks.Add([pscustomobject]@{
            Kind = 'h'; Level = $heading.Groups[1].Value.Length; Text = $text; Plain = $plain
            Id = (New-Anchor $plain $Taken); Html = '' })
         $i++
         continue
      }

      if (Test-TableStart $Lines $i) {
         $rows = New-Object 'System.Collections.Generic.List[string]'
         $rows.Add($line)
         $i += 2
         while ($i -lt $n -and $Lines[$i] -match '^\s*\|') { $rows.Add($Lines[$i]); $i++ }
         $blocks.Add((New-HtmlBlock (Format-Table $rows.ToArray())))
         continue
      }

      if ($line -match $RX_QUOTE) {
         $inner = New-Object 'System.Collections.Generic.List[string]'
         while ($i -lt $n -and $Lines[$i] -match $RX_QUOTE) { $inner.Add(($Lines[$i] -replace '^\s*> ?', '')); $i++ }
         $blocks.Add((New-HtmlBlock (Format-Callout (Read-Blocks $inner.ToArray() $Taken))))
         continue
      }

      $first = [regex]::Match($line, $RX_ITEM)
      if ($first.Success) {
         $indent  = $first.Groups[1].Value.Length
         $ordered = $first.Groups[3].Success
         $start   = 1
         if ($ordered) { $start = [int]$first.Groups[3].Value }
         $items = New-Object 'System.Collections.Generic.List[object]'
         while ($i -lt $n) {
            $l = $Lines[$i]
            $item = [regex]::Match($l, $RX_ITEM)
            if ($item.Success -and $item.Groups[1].Value.Length -le $indent -and $item.Groups[3].Success -eq $ordered) {
               $lines1 = New-Object 'System.Collections.Generic.List[string]'
               $lines1.Add($item.Groups[4].Value.Trim())
               $items.Add($lines1)
               $i++
               continue
            }
            if ($l -match '^\s*$') { break }
            # An indented line, or one that starts no block, goes on the item.
            if ($l -match '^\s+\S' -or -not (Test-BlockStart $Lines $i)) {
               if ($item.Success) { Write-Warning ('A list inside a list is read as text: ' + $l.Trim()) }
               $items[$items.Count - 1].Add($l.Trim())
               $i++
               continue
            }
            break
         }
         $blocks.Add((New-HtmlBlock (Format-List $ordered $start $items)))
         continue
      }

      $para = New-Object 'System.Collections.Generic.List[string]'
      $para.Add($line.Trim())
      $i++
      while ($i -lt $n -and $Lines[$i] -notmatch '^\s*$' -and -not (Test-BlockStart $Lines $i)) {
         $para.Add($Lines[$i].Trim())
         $i++
      }
      $blocks.Add((New-HtmlBlock ('<p>' + (ConvertFrom-MarkdownInline ($para -join ' ')) + '</p>')))
   }
   return ,$blocks
}

# ------------------------------------------------------------------- page --
function Convert-Guide {
   param([string] $MdPath, [string] $Page, [string] $Wordmark)
   $name  = [System.IO.Path]::GetFileName($MdPath)
   $lines = [System.IO.File]::ReadAllText($MdPath).Replace("`r`n", "`n").Replace("`r", "`n").Split("`n")
   $taken = @{}

   $i = 0
   while ($i -lt $lines.Count -and $lines[$i] -match '^\s*$') { $i++ }
   $h1 = $null
   if ($i -lt $lines.Count) { $h1 = [regex]::Match($lines[$i], '^#\s+(.+?)\s*$') }
   if ($null -eq $h1 -or -not $h1.Success) { throw ($name + ': its first line is not the title (# ...).') }
   $title = $h1.Groups[1].Value
   $i++

   # The introduction: the paragraphs up to the first rule or ## heading.
   $intro = New-Object 'System.Collections.Generic.List[string]'
   $para  = New-Object 'System.Collections.Generic.List[string]'
   while ($i -lt $lines.Count -and $lines[$i] -notmatch $RX_RULE -and $lines[$i] -notmatch '^##') {
      if ($lines[$i] -match '^\s*$') {
         if ($para.Count) { $intro.Add((ConvertFrom-MarkdownInline ($para -join ' '))); $para.Clear() }
      } else {
         $para.Add($lines[$i].Trim())
      }
      $i++
   }
   if ($para.Count) { $intro.Add((ConvertFrom-MarkdownInline ($para -join ' '))) }

   $rest = @()
   if ($i -lt $lines.Count) { $rest = $lines[$i..($lines.Count - 1)] }
   $blocks = Read-Blocks $rest $taken

   # Sections (##) and cards (###), each with the blocks under it.
   $units = New-Object 'System.Collections.Generic.List[object]'
   $unit  = $null
   foreach ($b in $blocks) {
      if ($b.Kind -eq 'h' -and $b.Level -le 3) {
         if ($b.Level -eq 1) { Write-Warning ($name + ': a second title is read as a section: ' + $b.Plain) }
         $kind = 'card'
         if ($b.Level -le 2) { $kind = 'section' }
         $unit = [pscustomobject]@{ Kind = $kind; Head = $b; Parts = (New-Object 'System.Collections.Generic.List[string]') }
         $units.Add($unit)
         continue
      }
      $html = $b.Html
      if ($b.Kind -eq 'h') {
         $html = '<h4 id="' + $b.Id + '">' + (ConvertFrom-MarkdownInline $b.Text) +
                 '<a class="anchor" href="#' + $b.Id + '" aria-label="Link to this section">#</a></h4>'
      }
      if ($null -eq $unit) {
         $unit = [pscustomobject]@{ Kind = 'lead'; Head = $null; Parts = (New-Object 'System.Collections.Generic.List[string]') }
         $units.Add($unit)
      }
      $unit.Parts.Add($html)
   }

   $rendered = New-Object 'System.Collections.Generic.List[string]'
   foreach ($u in $units) {
      $parts = $u.Parts -join "`n"
      if ($u.Kind -eq 'section') {
         $h = '    <h2 id="' + $u.Head.Id + '">' + (ConvertFrom-MarkdownInline $u.Head.Text) +
              '<a class="anchor" href="#' + $u.Head.Id + '" aria-label="Link to this section">#</a></h2>'
         if ($u.Parts.Count) { $h += "`n`n" + $parts }
         $rendered.Add($h)
      } elseif ($u.Kind -eq 'card') {
         $inside = ''
         if ($u.Parts.Count) { $inside = $parts + "`n" }
         $rendered.Add('    <details class="card" open>' + "`n" +
                       '      <summary>' + "`n" +
                       '        <span class="sum-left"><span class="sum-tag">SECTION</span> <span id="' + $u.Head.Id + '">' +
                       (ConvertFrom-MarkdownInline $u.Head.Text) + '</span></span>' + "`n" +
                       '        <span class="sum-arrow">&#9654;</span>' + "`n" +
                       '      </summary>' + "`n" +
                       '      <div class="card-body">' + "`n" +
                       $inside +
                       '      </div>' + "`n" +
                       '    </details>')
      } else {
         $rendered.Add($parts)
      }
   }

   # The contents: each section, and under it its cards.
   $toc = New-Object System.Text.StringBuilder
   [void]$toc.Append('  <nav class="toc" aria-label="Contents">' + "`n" + '    <p class="toc-title">Contents</p>' + "`n" + '    <ol>' + "`n")
   $open = $false
   for ($k = 0; $k -lt $units.Count; $k++) {
      $u = $units[$k]
      if ($u.Kind -eq 'lead') { continue }
      $a = '<a href="#' + $u.Head.Id + '">' + (ConvertTo-HtmlText $u.Head.Plain -Quotes) + '</a>'
      if ($u.Kind -eq 'card' -and $open) {
         [void]$toc.Append('          <li>' + $a + '</li>' + "`n")
         continue
      }
      if ($open) { [void]$toc.Append('        </ol>' + "`n" + '      </li>' + "`n"); $open = $false }
      if ($u.Kind -eq 'section' -and $k + 1 -lt $units.Count -and $units[$k + 1].Kind -eq 'card') {
         [void]$toc.Append('      <li>' + $a + "`n" + '        <ol>' + "`n")
         $open = $true
      } else {
         [void]$toc.Append('      <li>' + $a + '</li>' + "`n")
      }
   }
   if ($open) { [void]$toc.Append('        </ol>' + "`n" + '      </li>' + "`n") }
   [void]$toc.Append('    </ol>' + "`n" + '  </nav>')

   $kicker = 'Guide'
   if ($name -match 'Technical') { $kicker = 'Technical Implementation Guide' }
   elseif ($name -match 'User') { $kicker = 'User Guide' }

   $body = '  <header class="top">' + "`n" +
           '    <p class="kicker">' + $kicker + '</p>' + "`n" +
           '    <h1>' + (ConvertFrom-MarkdownInline $title) + '</h1>' + "`n"
   if ($intro.Count) { $body += '    <p class="intro">' + ($intro -join ' ') + '</p>' + "`n" }
   $body += '  </header>' + "`n`n" + $toc.ToString() + "`n`n" +
            '  <main>' + "`n" + ($rendered -join "`n`n") + "`n" + '  </main>'

   # "Documentation" in the brand bar leads to the guide's own contents, or
   # to the top of the page.
   $homeLink = '#top'
   if ($taken.ContainsKey('contents')) { $homeLink = '#contents' }

   # The body last, so that nothing in a guide is read as a placeholder.
   $html = $Page.Replace('{{TITLE}}', (ConvertTo-HtmlText (ConvertTo-PlainText $title)))
   $html = $html.Replace('{{WORDMARK}}', $Wordmark).Replace('{{HOME}}', $homeLink).Replace('{{SOURCE}}', $name)
   $html = ConvertTo-Ascii ($html.Replace('{{BODY}}', $body))

   # Every link within the page must lead to a heading of it.
   $ids = @{}
   foreach ($m in [regex]::Matches($html, ' id="([^"]+)"')) { $ids[$m.Groups[1].Value] = $true }
   foreach ($m in [regex]::Matches($html, 'href="#([^"]*)"')) {
      $to = $m.Groups[1].Value
      if ($to -ne 'top' -and -not $ids.ContainsKey($to)) { Write-Warning ($name + ': a link to #' + $to + ', which no heading has.') }
   }
   return $html
}

# ------------------------------------------------------------------- main --
$page     = [System.IO.File]::ReadAllText((Join-Path $template 'page.html')).Replace("`r`n", "`n")
$wordmark = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $template 'wordmark.png')))
$utf8     = New-Object System.Text.UTF8Encoding($false)

$behind = 0
foreach ($md in @(Get-ChildItem -LiteralPath $docsDir -Filter '*.md' | Where-Object { $_.Extension -eq '.md' } | Sort-Object Name)) {
   $htmlPath = [System.IO.Path]::ChangeExtension($md.FullName, '.html')
   $htmlName = [System.IO.Path]::GetFileName($htmlPath)
   $html = Convert-Guide $md.FullName $page $wordmark
   if (-not $Check) {
      [System.IO.File]::WriteAllText($htmlPath, $html, $utf8)
      Write-Output ('  docs\' + $md.Name + '  ->  ' + $htmlName)
      continue
   }
   if (-not (Test-Path -LiteralPath $htmlPath)) {
      Write-Output ('  missing:       docs\' + $htmlName)
      $behind++
   } elseif ([string]::CompareOrdinal([System.IO.File]::ReadAllText($htmlPath).Replace("`r`n", "`n"), $html) -ne 0) {
      Write-Output ('  behind its md: docs\' + $htmlName)
      $behind++
   } else {
      Write-Output ('  up to date:    docs\' + $htmlName)
   }
}
if ($Check -and $behind) { exit 1 }
exit 0
