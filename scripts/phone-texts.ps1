<#
.SYNOPSIS
Reads and sends the paired phone's texts through the Phone Link window with Windows UI Automation.

.DESCRIPTION
Commands:
  threads                Every conversation in the window's list, newest first, with its
                         participants and whether it has unread messages. No message text.
  read <conversation> [<conversation> ...]
                         Each conversation's messages, oldest first, under its own heading.
  send <conversation>    Types a message into Phone Link and presses Send, then prints the
                         message as the conversation shows it.
  picture <conversation> <id>
                         Saves a picture that read printed as [image <id>] and prints its path.
  contact <name or number> [<name or number> ...]
                         Each matching contact's saved name and every number Phone Link holds
                         for it, including people never texted.
  help                   This text.

A <conversation> is its participants as threads prints them, or names separated by commas
that pick out one conversation. For read, each separate argument is one conversation, and
names that fit several conversations exactly read them all. For send and picture, separate
arguments are the names of one conversation. send also takes names or numbers that no
conversation has yet, and starts a new one with them. Anywhere a name is taken, a phone
number also works.

Options:
  -With <name> [<name> ...]
                         threads: only conversations that include every name. A name with
                         digits also matches the end of a phone number.
  -Since <when>          read: messages at or after <when>.
  -Until <when>          read: messages up to and including <when>.
  -From <name> [<name> ...]
                         read: only messages whose sender contains a name, or whose number
                         ends with its digits. "me" is the phone's owner, messages not yet
                         sent included, and "me (not sent)" is those alone.
  -Grep <regex>          read: only messages matching this case-insensitive .NET regex.
  -Last <n>              read: only the newest <n> of the messages that pass the other filters.
  -Text <text>           send: the message. A line break in it stays a line break.
  -Attach <path> [<path> ...]
                         send: image files to attach, by full path. Phone Link sends .bmp, .dib,
                         .gif, .jpg, .jpeg, .pjpeg, .png, .tif, .tiff, and .ico. More pictures
                         than one message holds go out as several messages, the text with the first.
  -Draft                 send: leave the message in Phone Link's message box, unsent, and
                         bring the window forward for the user to press Send.
  -Out <folder>          picture: save into this folder instead of the phone-link folder in the
                         system temp folder, where saved pictures are deleted after a day.
  -Json                  threads, read, contact: one JSON object per line.

A list option takes the names or paths after it until the next option, and a single
argument may also hold several, names separated by commas and paths by |.

A <when> is a local day as yyyy-MM-dd, or a local minute the way the text output prints it
or the way -Json prints it. A bound covers the whole day or minute written.

The script opens Phone Link when it is closed and needs no foreground window. read, send,
and picture switch the window to their conversation. threads, read, picture, and contact
never send. send types and presses buttons through UI Automation, with no keystrokes or mouse.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File phone-texts.ps1 threads -With "Alex Doe"
powershell -NoProfile -ExecutionPolicy Bypass -File phone-texts.ps1 read "Alex Doe" "Alex Doe, Sam Roe" -Since 2026-01-05
powershell -NoProfile -ExecutionPolicy Bypass -File phone-texts.ps1 send "Alex Doe" -Text "On my way"
powershell -NoProfile -ExecutionPolicy Bypass -File phone-texts.ps1 picture "Alex Doe" 20260105-1432-1
powershell -NoProfile -ExecutionPolicy Bypass -File phone-texts.ps1 contact "Alex Doe"
#>
$ErrorActionPreference = 'Stop'

$script:minimizedWindow = $null
$script:composed = $false
$script:sendPressed = $false
$script:addingChips = $false
$script:sentParts = @()
$script:unsentParts = @()
$script:returnTo = $null
$Command = ''
# Any error the script did not foresee still ends in one error line, with the box emptied, and after Send with the warning that it may have gone out.
# UI Automation reports a control that turned off or went away as a bare "Unrecognized error", so those two are named.
trap {
  $e = $_.Exception
  $what = if ($e.GetType().Name -eq 'ElementNotEnabledException') { 'a Phone Link control was off when the script pressed it' }
  elseif ($e.GetType().Name -eq 'ElementNotAvailableException') { 'part of the Phone Link window went away while the script used it, as the window changed' }
  else { $e.Message.Trim().TrimEnd('.') }
  if ($script:sendPressed) { Fail "after Send was pressed: $what. The message may have been sent. $($script:check)" }
  Fail "$what."
}
# A minimized window builds no rows, so a run restores it without focus and minimizes it again on every way out.
function Restore-Window { if ($script:minimizedWindow) { [void][PhoneTexts.Native]::ShowWindow($script:minimizedWindow, 7); $script:minimizedWindow = $null } }
function Fail([string]$message) {
  if ($script:addingChips) { $script:addingChips = $false; try { Remove-Chips; (Pattern (Get-Input) ([System.Windows.Automation.ValuePattern])).SetValue('') } catch { } }
  if ($script:composed -and -not (Clear-Compose)) { $message += " The message box could not be emptied, so empty it in Phone Link before anything else is sent." }
  if ($Command -eq 'send') {
    # A send that splits its pictures across messages says which messages went out before this one failed.
    if ($script:sentParts.Count) { $message += " Already sent: $($script:sentParts -join '; '). Not sent: $($script:unsentParts -join ', ')." }
    elseif (-not $script:sendPressed -and $message -notmatch 'Nothing was sent') { $message += ' Nothing was sent.' }
  }
  if ($script:returnTo) { $back = $script:returnTo; $script:returnTo = $null; try { [void](Open-Conversation $back) } catch { } }
  Restore-Window
  # Written past the pipeline, so a failure inside a function whose output is captured still prints.
  [Console]::Out.WriteLine("error: $message")
  exit 1
}

# Arguments are read here rather than bound by PowerShell, so a list can be several arguments or one string split on its separator.
$listOptions = 'With', 'From', 'Attach'
$valueOptions = 'Since', 'Until', 'Grep', 'Last', 'Text', 'Out'
$switchOptions = 'Draft', 'Json'
$allowed = @{
  threads = @('With', 'Json')
  read    = @('Since', 'Until', 'From', 'Grep', 'Last', 'Json')
  send    = @('Text', 'Attach', 'Draft')
  picture = @('Out')
  contact = @('Json')
  help    = @()
}
$tokens = @(foreach ($a in $args) { foreach ($x in @($a)) { [string]$x } })
$given = @{}
$positional = New-Object System.Collections.Generic.List[string]
$k = 0
if ($tokens.Count -and $tokens[0] -notmatch '^-[A-Za-z]+$') { $Command = $tokens[0].ToLowerInvariant(); $k = 1 }
if (-not $Command) { $Command = 'help' }
if (-not $allowed.ContainsKey($Command)) { Fail "unknown command `"$Command`". Commands: threads, read, send, picture, contact, help." }
$into = $null
for (; $k -lt $tokens.Count; $k++) {
  $t = $tokens[$k]
  if ($t -match '^-([A-Za-z]+)$') {
    $name = @($listOptions + $valueOptions + $switchOptions | Where-Object { $_ -eq $Matches[1] })
    if (-not $name.Count) { Fail "$Command does not take $t." }
    $name = $name[0]
    if ($allowed[$Command] -notcontains $name) { Fail "$Command does not take -$name." }
    if ($given.ContainsKey($name)) { Fail "-$name is given twice." }
    $into = $null
    if ($switchOptions -contains $name) { $given[$name] = $true }
    elseif ($valueOptions -contains $name) {
      if ($k + 1 -ge $tokens.Count) { Fail "-$name needs a value." }
      $k++; $given[$name] = $tokens[$k]
    } else { $given[$name] = New-Object System.Collections.Generic.List[string]; $into = $given[$name] }
  } elseif ($null -ne $into) { $into.Add($t) }
  else { $positional.Add($t) }
}
foreach ($name in $listOptions) { if ($given.ContainsKey($name) -and -not $given[$name].Count) { Fail "-$name needs at least one entry." } }
$Json = [bool]$given['Json']
$Draft = [bool]$given['Draft']
$Text = [string]$given['Text']
$Last = -1
if ($given.ContainsKey('Last')) { if (-not [int]::TryParse($given['Last'], [ref]$Last) -or $Last -lt 1) { Fail '-Last needs a whole number of 1 or more.' } }

# Help is the comment block above, printed from the script's own text.
if ($Command -eq 'help') {
  if ($positional.Count) { Fail 'help takes no arguments.' }
  $source = $MyInvocation.MyCommand.ScriptBlock.ToString()
  Write-Output ($source.Substring($source.IndexOf('<#') + 2, $source.IndexOf('#>') - $source.IndexOf('<#') - 2).Trim())
  exit 0
}

function Split-List([string[]]$values, [string]$separator, [string]$option) {
  $parts = @(foreach ($v in $values) { $v -split $separator | ForEach-Object { $_.Trim() } })
  if ($parts -contains '') { Fail "$option has an empty entry." }
  $parts
}
$withNames = @(if ($given.ContainsKey('With')) { Split-List $given['With'] ',' '-With' })
$fromNames = @(if ($given.ContainsKey('From')) { Split-List $given['From'] ',' '-From' })
$attachPaths = @(if ($given.ContainsKey('Attach')) { Split-List $given['Attach'] '\|' '-Attach' })
foreach ($p in $positional) { if (-not $p.Trim()) { Fail 'a conversation or name is empty.' } }

# Each command's arguments: read takes conversations, send one conversation's names, picture those names and an id, contact people.
$pictureId = $null
switch ($Command) {
  'threads' { if ($positional.Count) { Fail "threads takes no conversation. Use -With to keep only the ones that include a name." } }
  'read' { if (-not $positional.Count) { Fail 'read needs a conversation, as threads prints its participants.' } }
  'send' { if (-not $positional.Count) { Fail 'send needs a conversation, as threads prints its participants, or names or numbers.' } }
  'contact' { if (-not $positional.Count) { Fail 'contact needs a name or a number.' } }
  'picture' {
    if ($positional.Count -lt 2) { Fail 'picture needs a conversation and the id read printed, as in [image <id>].' }
    $pictureId = $positional[$positional.Count - 1].Trim()
    if ($pictureId -notmatch '^(?:image )?(?<day>\d{8})-(?<time>\d{4})-(?<n>\d+)$') { Fail "`"$pictureId`" is not a picture id. read prints each picture as [image <id>], such as [image 20260105-1432-1]." }
    $pictureId = "$($Matches['day'])-$($Matches['time'])-$($Matches['n'])"
    $positional.RemoveAt($positional.Count - 1)
  }
}
# send and picture take one conversation, so its names may arrive as separate arguments or as one.
if ($Command -in 'send', 'picture') { $one = $positional -join ', '; $positional.Clear(); $positional.Add($one) }

$us = [Globalization.CultureInfo]::GetCultureInfo('en-US')

# Saved pictures go in a phone-link folder in the user's temp folder, and those older than a day are deleted on every run.
$userTemp = [Environment]::GetEnvironmentVariable('TEMP', 'User')
if (-not $userTemp -or -not (Test-Path -LiteralPath $userTemp)) { $userTemp = [IO.Path]::GetTempPath() }
$pictureDir = Join-Path $userTemp 'phone-link'
try {
  if (Test-Path -LiteralPath $pictureDir) {
    Get-ChildItem -LiteralPath $pictureDir -File -Filter '*.png' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Force
  }
} catch { }

# The window shows times to the minute, so every time compared with them is cut to its minute.
function Get-Minute([datetime]$t) { $t.Date.AddHours($t.Hour).AddMinutes($t.Minute) }

# A bound names a span, the whole day or minute written, returned as its start and its end.
function Get-Span([string]$value, [string]$option) {
  $t = ($value.Trim() -replace '^[A-Za-z]{3} ', '')
  $day = [datetime]::MinValue
  if ([datetime]::TryParseExact($t, 'yyyy-MM-dd', $us, 'None', [ref]$day)) { return @($day, $day.AddDays(1)) }
  foreach ($format in 'yyyy-MM-dd hh:mmtt', 'yyyy-MM-dd h:mmtt', 'yyyy-MM-dd hh:mm tt', 'yyyy-MM-dd h:mm tt', 'yyyy-MM-dd HH:mm') {
    $minute = [datetime]::MinValue
    if ([datetime]::TryParseExact($t, $format, $us, 'None', [ref]$minute)) { return @($minute, $minute.AddMinutes(1)) }
  }
  if ($t -match 'T.*([+-]\d{2}:\d{2}|Z)$') {
    $zoned = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse($t, $us, 'None', [ref]$zoned)) {
      $start = Get-Minute $zoned.LocalDateTime
      return @($start, $start.AddMinutes(1))
    }
  }
  Fail "-$option `"$value`" is not a day as yyyy-MM-dd or a time the way read prints it."
}
$sinceAt = $null; $untilAt = $null
if ($given.ContainsKey('Since')) { $sinceAt = (Get-Span $given['Since'] 'Since')[0] }
if ($given.ContainsKey('Until')) { $untilAt = (Get-Span $given['Until'] 'Until')[1] }
if ($sinceAt -and $untilAt -and $sinceAt -ge $untilAt) { Fail '-Since is not before -Until.' }
$pattern = $null
if ($given.ContainsKey('Grep')) { try { $pattern = [regex]::new($given['Grep'], 'IgnoreCase') } catch { Fail "-Grep is not a valid regular expression: $($_.Exception.InnerException.Message)" } }

# send checks everything it was given before it touches the window.
$imageTypes = '.bmp', '.dib', '.gif', '.jpg', '.jpeg', '.pjpeg', '.png', '.tif', '.tiff', '.ico'
$files = @()
if ($Command -eq 'send') {
  if (-not $Text -and -not $attachPaths.Count) { Fail 'send needs -Text, -Attach, or both.' }
  foreach ($p in $attachPaths) {
    if ($p -notmatch '^([A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)') { Fail "-Attach `"$p`" is not a full path." }
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { Fail "-Attach `"$p`" is not a file." }
    if ($imageTypes -notcontains [IO.Path]::GetExtension($p).ToLowerInvariant()) { Fail "-Attach `"$p`" is not an image type Phone Link sends: $($imageTypes -join ' ')." }
    $files += (Get-Item -LiteralPath $p).FullName
  }
}
$outDir = $pictureDir
if ($given.ContainsKey('Out')) {
  $outDir = $given['Out'].Trim()
  if ($outDir -notmatch '^([A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)') { Fail "-Out `"$outDir`" is not a full path." }
  if (Test-Path -LiteralPath $outDir -PathType Leaf) { Fail "-Out `"$outDir`" is a file, not a folder." }
}

function Use-Native {
  if (-not ('PhoneTexts.Native' -as [type])) {
    Add-Type -Namespace PhoneTexts -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);
public delegate bool EnumProc(System.IntPtr h, System.IntPtr l);
[DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, System.IntPtr l);
[DllImport("user32.dll")] public static extern bool EnumChildWindows(System.IntPtr p, EnumProc f, System.IntPtr l);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(System.IntPtr h, System.Text.StringBuilder s, int n);
[DllImport("user32.dll")] public static extern bool IsWindow(System.IntPtr h);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(System.IntPtr h);
[DllImport("user32.dll")] public static extern System.IntPtr GetWindow(System.IntPtr h, uint cmd);
[DllImport("user32.dll")] public static extern System.IntPtr GetDlgItem(System.IntPtr h, int id);
[DllImport("user32.dll")] public static extern bool PostMessage(System.IntPtr h, uint m, System.IntPtr w, System.IntPtr l);
[DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageTimeoutW")]
public static extern System.IntPtr SendText(System.IntPtr h, uint m, System.IntPtr w, string l, uint flags, uint ms, out System.IntPtr result);
[DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageTimeoutW")]
public static extern System.IntPtr ReadText(System.IntPtr h, uint m, System.IntPtr w, System.Text.StringBuilder l, uint flags, uint ms, out System.IntPtr result);
[DllImport("user32.dll")] public static extern System.IntPtr SetProcessDpiAwarenessContext(System.IntPtr value);
[DllImport("user32.dll")] public static extern bool PrintWindow(System.IntPtr h, System.IntPtr hdc, uint flags);
[StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
[DllImport("user32.dll")] public static extern bool GetWindowRect(System.IntPtr h, out RECT r);
'@
  }
  [PhoneTexts.Native]
}
# A picture is cut from the window by its on-screen bounds, so the process measures in physical pixels, as the window draws.
if ($Command -eq 'picture') { [void](Use-Native)::SetProcessDpiAwarenessContext([System.IntPtr](-4)) }

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
$Scope = [System.Windows.Automation.TreeScope]
$All = [System.Windows.Automation.Condition]::TrueCondition
$CT = [System.Windows.Automation.ControlType]
function Cond($property, $value) { New-Object System.Windows.Automation.PropertyCondition($property, $value) }
function ById([string]$id) { Cond $AE::AutomationIdProperty $id }
function Pattern($element, $pattern) { $element.GetCurrentPattern($pattern::Pattern) }
$itemCond = Cond $AE::ControlTypeProperty $CT::ListItem
$prefix = 'Conversation with '

# Every label carries invisible direction marks around names, dates, and times.
function Clean([string]$s) { if ($null -eq $s) { '' } else { $s -replace '\p{Cf}', '' } }
function Get-Digits([string]$s) { $s -replace '\D', '' }
# A number is 7 or more digits written with nothing but phone number punctuation.
function Test-Number([string]$s) { $d = Get-Digits $s; $d.Length -ge 7 -and $d.Length -eq ($s -replace '[\s()+.-]', '').Length }
# Waits for a condition, checking it every 50 milliseconds for up to a number of seconds, and returns its last result.
function Wait-For([scriptblock]$test, [double]$seconds) {
  $until = (Get-Date).AddSeconds($seconds)
  do { $r = & $test; if ($r) { return $r }; Start-Sleep -Milliseconds 50 } while ((Get-Date) -lt $until)
  & $test
}
# The same, failing with the step it waited on when the time runs out, since a slow computer or Phone Link is the usual cause.
function Wait-Step([scriptblock]$test, [double]$seconds, [string]$step) {
  $r = Wait-For $test $seconds
  if (-not $r) { Fail "Phone Link took more than $seconds seconds to $step, so the computer or Phone Link is running slowly. Run again." }
  $r
}

function Find-Window { $AE::RootElement.FindFirst($Scope::Children, (Cond $AE::NameProperty 'Phone Link')) }
function Find-List { $l = $win.FindFirst($Scope::Descendants, (ById 'CVSListView')); if ($l -and $l.FindFirst($Scope::Descendants, $itemCond)) { $l } }
$win = Find-Window
$opened = $false
if (-not $win) {
  Start-Process explorer.exe 'shell:AppsFolder\Microsoft.YourPhone_8wekyb3d8bbwe!App'
  $win = Wait-Step { Find-Window } 15 'open its window'
  $opened = $true
}
$windowHandle = [System.IntPtr]$win.Current.NativeWindowHandle
$state = (Pattern $win ([System.Windows.Automation.WindowPattern])).Current.WindowVisualState
if ($state -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
  [void](Use-Native)::ShowWindow($windowHandle, 4)
  $script:minimizedWindow = $windowHandle
}
$list = Wait-For { Find-List } $(if ($opened) { 15 } elseif ($script:minimizedWindow) { 5 } else { 1 })
if (-not $list) { Fail 'the Phone Link window shows no conversation list. Open Messages in Phone Link and run again.' }
$listScroll = Pattern $list ([System.Windows.Automation.ScrollPattern])

function Get-Participants([string]$label) { ((Clean $label).Substring($prefix.Length) -split '\. (Unread messages|Message preview)\.')[0] }
# Rows are built as the list scrolls, which happens before SetScrollPercent returns, so each step is read at once.
function Set-ListPercent([double]$at) { if ([math]::Abs($listScroll.Current.VerticalScrollPercent - $at) -gt 0.01) { $listScroll.SetScrollPercent(-1, $at) } }

# The list builds only the rows near the view, so it is walked from top to bottom, keyed by each row's whole label,
# so two conversations with the same participants stay two. The second of them prints as "<participants> #2".
# The walk stops once every label in $stops has been seen.
function Get-Conversations([string[]]$stops) {
  $found = New-Object System.Collections.Generic.List[object]
  $keys = @{}; $counts = @{}; $labels = @{}
  $step = [math]::Max(1.0, $listScroll.Current.VerticalViewSize * 0.5)
  $at = 0.0
  while ($true) {
    if ($listScroll.Current.VerticallyScrollable) { Set-ListPercent ([math]::Min(100.0, $at)) }
    $new = @(foreach ($row in $list.FindAll($Scope::Descendants, $itemCond)) {
        $label = Clean $row.Current.Name
        if (-not $label.StartsWith($prefix)) { continue }
        $key = $label.Replace('. Unread messages.', '.')
        if ($keys.ContainsKey($key)) { continue }
        $keys[$key] = $true
        [pscustomobject]@{ Label = $label; Key = $key; Top = $row.Current.BoundingRectangle.Top }
      })
    foreach ($r in @($new | Sort-Object Top)) {
      $who = Get-Participants $r.Label
      $n = 1 + [int]$counts[$who]; $counts[$who] = $n
      $name = if ($n -gt 1) { "$who #$n" } else { $who }
      $labels[$name] = $true
      $found.Add([pscustomobject]@{ Label = $name; Participants = $who; People = @($who -split ', '); Unread = $r.Label.Contains('. Unread messages.'); Key = $r.Key; At = [math]::Min(100.0, $at); Same = 0 })
    }
    if ($stops.Count -and -not @($stops | Where-Object { -not $labels.ContainsKey($_) }).Count) { break }
    if (-not $listScroll.Current.VerticallyScrollable -or $at -ge 100.0) { break }
    $at += $step
  }
  if ($listScroll.Current.VerticallyScrollable) { Set-ListPercent 0 }
  foreach ($c in $found) { $c.Same = $counts[$c.Participants] }
  $found.ToArray()
}

# A name with digits also fits the end of a number, from 3 digits for reading and from 7 for sending.
$minDigits = if ($Command -eq 'send') { 7 } else { 3 }
function Test-Person([string]$name, [string]$person) {
  if ($person.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
  $d = Get-Digits $name
  return ($d.Length -ge $minDigits -and (Get-Digits $person).EndsWith($d))
}
function Test-Includes($conversation, [string[]]$names) {
  foreach ($n in $names) { if (-not ($conversation.People | Where-Object { Test-Person $n $_ })) { return $false } }
  return $true
}
# Exactly these people: each name fits a different person, and no one is left over.
function Test-Exactly($conversation, [string[]]$names) {
  $people = @($conversation.People)
  if ($people.Count -ne $names.Count) { return $false }
  function Match([int]$i, [bool[]]$taken) {
    if ($i -ge $names.Count) { return $true }
    for ($j = 0; $j -lt $people.Count; $j++) {
      if (-not $taken[$j] -and (Test-Person $names[$i] $people[$j])) {
        $taken[$j] = $true
        if (Match ($i + 1) $taken) { return $true }
        $taken[$j] = $false
      }
    }
    return $false
  }
  Match 0 (New-Object bool[] $people.Count)
}
# Up to five conversations whose participants share a word with what was asked, for an error that found nothing.
function Get-Similar([string[]]$names) {
  $words = @{}
  foreach ($n in $names) { foreach ($w in ($n.ToLowerInvariant() -split '[^\p{L}\p{N}]+')) { if ($w.Length -ge 2) { $words[$w] = $true } } }
  $scored = @(foreach ($c in $script:conversations) {
      $shared = @(($c.Participants.ToLowerInvariant() -split '[^\p{L}\p{N}]+') | Where-Object { $words.ContainsKey($_) } | Select-Object -Unique).Count
      if ($shared) { [pscustomobject]@{ Label = $c.Label; Shared = $shared } }
    })
  @($scored | Sort-Object Shared -Descending | Select-Object -First 5 | ForEach-Object { $_.Label })
}
function Get-NotFound([string]$what) {
  $near = @(Get-Similar @($what -split ','))
  if ($near.Count) { "`"$what`". These share a word with it:`n  " + ($near -join "`n  ") } else { "`"$what`". Run threads to see the conversations." }
}

function Get-Input { $win.FindFirst($Scope::Descendants, (ById 'InputTextBox')) }
# The label is "Send a message from <SIM>, Conversation with <participants>." and, once images are staged,
# ", <n> attachment(s) added , <file names>". Only the conversation part is compared, never the file names.
$inputLabelRx = [regex]'^Send a message from [^,]*, (?<who>(?:New c|C)onversation with .*?\.)(?:, \d+ attachments? added\b.*)?$'
function Get-InputConversation($i) { $m = $inputLabelRx.Match((Clean $i.Current.Name)); if ($m.Success) { $m.Groups['who'].Value } }
function Get-ConversationInput($conversation) {
  $i = Get-Input
  if ($i -and (Get-InputConversation $i) -eq "Conversation with $($conversation.Participants).") { $i }
}
$messageCond = New-Object System.Windows.Automation.AndCondition((Cond $AE::ControlTypeProperty $CT::List), (Cond $AE::NameProperty 'Messages'))
function Get-MessagePane { $p = $win.FindFirst($Scope::Descendants, $messageCond); if ($p -and $p.FindFirst($Scope::Children, $All)) { $p } }

# Selects a conversation's row and waits until the window shows it. Returns nothing when the row is not where the walk saw it.
function Select-Conversation($conversation) {
  # Another conversation with the same participants shows the same message box label, so that label proves nothing for it.
  if ($conversation.Same -le 1) { $box = Get-ConversationInput $conversation; if ($box) { return $box } }
  $old = @{}
  $p = Get-MessagePane; if ($p) { foreach ($item in $p.FindAll($Scope::Children, $All)) { $old[(Clean $item.Current.Name)] = $true } }
  if ($listScroll.Current.VerticallyScrollable) { Set-ListPercent $conversation.At }
  $row = Wait-For {
    foreach ($r in $list.FindAll($Scope::Descendants, $itemCond)) {
      $label = Clean $r.Current.Name
      if (-not $label.StartsWith($prefix)) { continue }
      if ($label.Replace('. Unread messages.', '.') -eq $conversation.Key -or ($conversation.Same -le 1 -and (Get-Participants $label) -eq $conversation.Participants)) { return $r }
    }
  } 1
  if (-not $row) { return }
  (Pattern $row ([System.Windows.Automation.SelectionItemPattern])).Select()
  if ($listScroll.Current.VerticallyScrollable) { Set-ListPercent 0 }
  # The message box is labeled "Send a message from <SIM>, Conversation with <participants>.", then any attachments,
  # so it tells when the window has switched, before anything is read from or typed into the conversation.
  $box = Wait-Step { Get-ConversationInput $conversation } 8 'switch to the conversation'
  # The pane has switched once it shows a message the previous conversation did not. Two conversations can share a message,
  # such as one text sent to both in the same minute, so one shared message does not hold the switch up. When every message
  # still matches after the wait, the two show the same messages, and reading either reads the same thing.
  if ($old.Count) {
    [void](Wait-For {
        $p = Get-MessagePane
        if ($p) { @($p.FindAll($Scope::Children, $All) | ForEach-Object { Clean $_.Current.Name } | Where-Object { $_.StartsWith('Message from ') -and -not $old.ContainsKey($_) }).Count }
      } 8)
  }
  $box
}
# A conversation that moved in the list while it was being found, because a message arrived, is found again by walking the list once more.
function Open-Conversation($conversation) {
  for ($try = 0; $try -lt 3; $try++) {
    $box = Select-Conversation $conversation
    if ($box) { return $box }
    $again = @((Get-Conversations @($conversation.Label)) | Where-Object { $_.Label -eq $conversation.Label })
    if (-not $again.Count) { Fail "the conversation `"$($conversation.Label)`" left the list while it was being found. Run threads to see the conversations." }
    $conversation = $again[0]
  }
  Fail "the conversation `"$($conversation.Label)`" kept moving in the list while it was being found, as messages arrived. Run again."
}

# A new message shows each recipient as a chip with a remove button.
function Get-Chips {
  $c = $win.FindFirst($Scope::Descendants, (ById 'ContactsScrollViewer'))
  if ($c) { $c.FindAll($Scope::Descendants, (ById 'RemoveButton')) | ForEach-Object { (Clean $_.Current.Name) -replace '^Remove recipient ', '' -replace ' - \d+ of \d+$', '' } }
}
# A new message that fails while its recipients go in loses the recipients it was given.
function Remove-Chips {
  for ($k = 0; $k -lt 20; $k++) {
    $c = $win.FindFirst($Scope::Descendants, (ById 'ContactsScrollViewer'))
    $b = if ($c) { $c.FindFirst($Scope::Descendants, (ById 'RemoveButton')) }
    if (-not $b) { break }
    $before = @(Get-Chips).Count
    (Pattern $b ([System.Windows.Automation.InvokePattern])).Invoke()
    [void](Wait-For { @(Get-Chips).Count -lt $before } 2)
  }
}
# Phone Link's new message lists contacts as the To box is filled in, each row showing a contact's name and then one of its numbers with its kind.
# The lookup empties the To box when it is done, and touches nothing when a new message holds recipients or text the user put there.
function Find-Contacts([string]$query) {
  if (-not $script:returnTo) {
    $i = Get-Input
    $now = if ($i) { Get-InputConversation $i }
    if ($now -and $now.StartsWith('Conversation with ')) {
      $who = $now.Substring($prefix.Length, $now.Length - $prefix.Length - 1)
      $back = @($script:conversations | Where-Object { $_.Participants -eq $who })
      if ($back.Count) { $script:returnTo = $back[0] }
    }
  }
  if (-not $win.FindFirst($Scope::Descendants, (ById 'ContactSuggestionsBox'))) {
    (Pattern ($win.FindFirst($Scope::Descendants, (ById 'NewMessageButton'))) ([System.Windows.Automation.InvokePattern])).Invoke()
  }
  $box = Wait-Step { $win.FindFirst($Scope::Descendants, (ById 'ContactSuggestionsBox')) } 5 'open a new message to look up contacts'
  $to = $box.FindFirst($Scope::Descendants, (Cond $AE::ControlTypeProperty $CT::Edit))
  $toValue = Pattern $to ([System.Windows.Automation.ValuePattern])
  $i = Get-Input
  if (@(Get-Chips).Count -or $toValue.Current.Value -or ($i -and (Pattern $i ([System.Windows.Automation.ValuePattern])).Current.Value)) {
    Fail "Phone Link's new message already holds recipients or text, so contacts were not looked up. Finish or clear that message in Phone Link first."
  }
  # Phone Link searches a number by its digits alone, and finds nothing for one written with + or dashes.
  $toValue.SetValue($(if (Test-Number $query) { Get-Digits $query } else { $query }))
  # The list fills in as Phone Link searches, so it is used once two reads 150 milliseconds apart agree, and an empty one after 3 seconds.
  $script:lastRows = $null
  $started = Get-Date
  $rows = Wait-For {
    $l = $win.FindFirst($Scope::Descendants, (ById 'SuggestionsList'))
    $f = @(if ($l) { $l.FindAll($Scope::Children, $itemCond) })
    $names_ = (@($f | ForEach-Object { Clean $_.Current.Name }) -join "`n")
    if ($f.Count -and $names_ -eq $script:lastRows) { , $f }
    elseif (-not $f.Count -and ((Get-Date) - $started).TotalSeconds -ge 3) { , @('none') }
    else { $script:lastRows = $names_; Start-Sleep -Milliseconds 100; $null }
  } 8
  $found = @(foreach ($item in @($rows | Where-Object { $_ -isnot [string] })) {
      $parts = @($item.FindAll($Scope::Descendants, (Cond $AE::ControlTypeProperty $CT::Text)) | ForEach-Object { Clean $_.Current.Name })
      if ($parts.Count -ge 2 -and (Get-Digits $parts[1]).Length -ge 3) {
        $m = [regex]::Match($parts[1], '^(?<number>.*?)\s*\((?<kind>[^)]*)\)$')
        $number = if ($m.Success) { $m.Groups['number'].Value } else { $parts[1] }
        $kind = if ($m.Success) { $m.Groups['kind'].Value } else { '' }
        [pscustomobject]@{ Item = $item; Name = $parts[0]; Number = $number; Kind = $kind }
      }
    })
  $toValue.SetValue('')
  # A contact fits a number by its digits and a name by containing it.
  $digits = Get-Digits $query
  if (Test-Number $query) { @($found | Where-Object { $d = Get-Digits $_.Number; $d.EndsWith($digits) -or $digits.EndsWith($d) }) }
  else { @($found | Where-Object { $_.Name.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
}
# After a lookup the window goes back to the conversation it showed before.
function Restore-View {
  if ($script:returnTo) { $back = $script:returnTo; $script:returnTo = $null; [void](Open-Conversation $back) }
}
# A number fits a conversation whose participant shows that number. A saved contact shows a name instead,
# so a number that fits no participant is looked up and stands for that contact's name.
function Resolve-Numbers([string[]]$names) {
  foreach ($n in $names) {
    if ((Test-Number $n) -and -not @($script:conversations | Where-Object { $_.People | Where-Object { Test-Person $n $_ } }).Count) {
      $who = @(Find-Contacts $n | ForEach-Object { $_.Name } | Select-Object -Unique)
      if ($who.Count -gt 1) { Fail ("`"$n`" is a number of $($who.Count) contacts:`n  " + ($who -join "`n  ")) }
      if ($who.Count) { $who[0] } else { $n }
    } else { $n }
  }
}

$bodyCond = ById 'MessageBody'
$imageCond = ById 'ImagePresenter'
$attachCond = ById 'AttachmentsScrollViewer'
$whenRx = [regex]::new('(?<when>(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{1,2}, \d{4} \d{1,2}:\d{2} [AP]M)(?: - (?<status>[^.]*))?\.', 'RightToLeft')
$shortRx = [regex]::new('(?<day>\d{1,2}/\d{1,2}/\d{4}) at (?<time>\d{1,2}:\d{2} [AP]M)\.', 'RightToLeft')

# A row's attachments, each with whether it is a picture and its file name.
function Get-Attachments($item) {
  $box = $item.FindFirst($Scope::Descendants, $attachCond)
  if ($box) {
    foreach ($a in $box.FindAll($Scope::Descendants, $itemCond)) {
      [pscustomobject]@{ Image = [bool]$a.FindFirst($Scope::Subtree, $imageCond); Name = Clean $a.Current.Name }
    }
  }
}
# A row's key is its label with its attachments' file names, since two pictures from one sender in one minute have the same label.
function Get-RowKey($item, [string]$label) {
  if ($label -match '\. (Image|\d+ attachments?)\. |Press Tab') { $label + "`n" + ((@(Get-Attachments $item) | ForEach-Object { $_.Name }) -join "`n") } else { $label }
}
# A row's label is "Message from <sender>. [Image. | <n> attachments. ]<text>. <date> <time> - <status>. <short date>." with the short date sometimes unfilled.
function Read-Row($item, [string]$label) {
  $body = ''
  $b = $item.FindFirst($Scope::Descendants, $bodyCond)
  if ($b) { $body = (Clean $b.Current.Name).Trim() }
  $rest = $label.Substring('Message from '.Length)
  $cut = -1
  if ($body) { $cut = $rest.IndexOf('. ' + $body.Split("`n")[0].Trim()) }
  if ($cut -lt 0) { $cut = $rest.IndexOf('. ') }
  $who = if ($cut -ge 0) { $rest.Substring(0, $cut) } else { $rest }
  $who = $who -replace '\. (Image|\d+ attachments?)$', ''
  $time = $null; $status = ''
  $m = $whenRx.Match($label)
  if ($m.Success) { $time = [datetime]::ParseExact($m.Groups['when'].Value, 'MMM d, yyyy h:mm tt', $us); $status = $m.Groups['status'].Value }
  else { $s = $shortRx.Match($label); if ($s.Success) { $time = [datetime]::ParseExact("$($s.Groups['day'].Value) $($s.Groups['time'].Value)", 'M/d/yyyy h:mm tt', $us) } }
  $own = $who -eq 'you'
  $unsent = $own -and $status -and -not $status.StartsWith('Sent')
  $sender = if ($unsent) { 'me (not sent)' } elseif ($own) { 'me' } else { $who }
  [pscustomobject]@{ Time = $time; From = $sender; Own = $own; Unsent = $unsent; Status = $status; Text = $body; Attachments = @(Get-Attachments $item); Pictures = @(); Key = ''; At = 100.0 }
}
function Get-Label($m) {
  $parts = @()
  if ($m.Text) { $parts += $m.Text }
  if ($m.Attachments.Count) {
    $k = 0
    $parts += '[' + ((@(foreach ($a in $m.Attachments) { if ($a.Image) { if ($m.Pictures[$k]) { "image $($m.Pictures[$k])" } else { 'image' }; $k++ } else { 'attachment' } })) -join ', ') + ']'
  }
  if ($parts.Count) { $parts -join ' ' } else { '[no text]' }
}
function Format-Time($t) { if ($t) { $t.ToString('ddd yyyy-MM-dd hh:mmtt', $us) } else { 'no date' } }
function Format-Line($m) { "$(Format-Time $m.Time) | $($m.From): " + ((Get-Label $m) -replace "\r?\n", "`n    ") }

# The pane builds only the rows near the view, so it is walked from the newest message up until $enough says the rows found reach far enough.
# Rows found on each step sit above every row found before, so they go in front, keeping the pane's order.
function Read-Pane($pane, [scriptblock]$enough) {
  $paneScroll = Pattern $pane ([System.Windows.Automation.ScrollPattern])
  $seen = @{}
  $rows = New-Object System.Collections.Generic.List[object]
  $harvest = {
    param([double]$at)
    $new = New-Object System.Collections.Generic.List[object]
    foreach ($item in $pane.FindAll($Scope::Children, $All)) {
      $label = Clean $item.Current.Name
      if (-not $label.StartsWith('Message from ')) { continue }
      $key = Get-RowKey $item $label
      if ($seen.ContainsKey($key)) { continue }
      $seen[$key] = $true
      $m = Read-Row $item $label
      $m.Key = $key; $m.At = $at
      $new.Add($m)
    }
    $rows.InsertRange(0, $new)
  }
  $script:reachedTop = $true
  if ($paneScroll.Current.VerticallyScrollable) {
    $script:reachedTop = $false
    $step = [math]::Max(0.3, $paneScroll.Current.VerticalViewSize * 0.8)
    $at = 100.0
    while ($true) {
      # Like the list, the pane builds its rows before SetScrollPercent returns, so each step is read at once.
      $paneScroll.SetScrollPercent(-1, [math]::Max(0.0, $at))
      & $harvest ([math]::Max(0.0, $at))
      if (& $enough $rows) { break }
      if ($at -le 0) {
        # At the top the pane loads older messages, so it waits for nothing new to appear before calling the top reached.
        Start-Sleep -Milliseconds 1500
        $before = $rows.Count; & $harvest 0.0
        if ($rows.Count -eq $before) { $script:reachedTop = $true; break }
      }
      $at -= $step
    }
    $paneScroll.SetScrollPercent(-1, 100)
  } else { & $harvest 100.0 }
  # Each picture's id is its minute and its place among the pictures of that minute, counted in the pane's order.
  $perMinute = @{}
  foreach ($m in $rows) {
    $ids = @(foreach ($a in $m.Attachments) {
        if ($a.Image) {
          if ($m.Time) { $stamp = $m.Time.ToString('yyyyMMdd-HHmm', $us); $perMinute[$stamp] = 1 + [int]$perMinute[$stamp]; "$stamp-$($perMinute[$stamp])" } else { '' }
        }
      })
    $m.Pictures = $ids
  }
  $rows.ToArray()
}
function Get-Oldest($rows) { $t = @($rows | Where-Object { $_.Time } | ForEach-Object { $_.Time } | Sort-Object); if ($t.Count) { $t[0] } else { $null } }

# The commands that find conversations walk the list, and stop once every conversation named exactly as threads prints it is found.
# contact walks only as far as the conversation the window shows, to go back to it after the lookup.
$stops = @(if ($Command -ne 'threads' -and $Command -ne 'contact') { $positional | ForEach-Object { $_.Trim() } })
$walk = $true
if ($Command -eq 'contact') {
  $i = Get-Input
  $now = if ($i) { Get-InputConversation $i }
  if ($now -and $now.StartsWith($prefix)) { $stops = @($now.Substring($prefix.Length, $now.Length - $prefix.Length - 1)) } else { $walk = $false }
}
$script:conversations = @(if ($walk) { Get-Conversations $stops })
if ($walk -and -not $script:conversations.Count) { Fail 'the conversation list is empty. Open Messages in Phone Link and run again.' }

if ($Command -eq 'contact') {
  $people = @(Split-List $positional ',' 'contact')
  $results = @(foreach ($q in $people) {
      $fits = @(Find-Contacts $q)
      if (-not $fits.Count) { Restore-View; Fail "no contact in Phone Link matches `"$q`"." }
      $fits
    })
  Restore-View
  $byName = [ordered]@{}
  foreach ($r in $results) {
    if (-not $byName.Contains($r.Name)) { $byName[$r.Name] = New-Object System.Collections.Generic.List[object] }
    if (-not @($byName[$r.Name] | Where-Object { $_.Number -eq $r.Number }).Count) { $byName[$r.Name].Add($r) }
  }
  foreach ($name in $byName.Keys) {
    if ($Json) { [pscustomobject]@{ name = $name; numbers = @($byName[$name] | ForEach-Object { [pscustomobject]@{ number = $_.Number; kind = $_.Kind } }) } | ConvertTo-Json -Compress -Depth 4 }
    else { "$($name): " + (($byName[$name] | ForEach-Object { if ($_.Kind) { "$($_.Number) ($($_.Kind))" } else { $_.Number } }) -join ', ') }
  }
  Restore-Window
  exit 0
}

if ($Command -eq 'threads') {
  $shown = $script:conversations
  if ($withNames.Count) {
    $names = @(Resolve-Numbers $withNames)
    Restore-View
    $shown = @($script:conversations | Where-Object { Test-Includes $_ $names })
    if (-not $shown.Count) { Fail ("no conversation includes " + (Get-NotFound ($withNames -join ', '))) }
  }
  if (-not $Json) { Write-Output "$($shown.Count) of $($script:conversations.Count) conversations" }
  foreach ($c in $shown) {
    if ($Json) { [pscustomobject]@{ conversation = $c.Label; participants = $c.People; unread = $c.Unread } | ConvertTo-Json -Compress }
    elseif ($c.Unread) { "$($c.Label)`t(unread)" }
    else { $c.Label }
  }
  Restore-Window
  exit 0
}

# Each conversation argument resolves to the conversations it names: the one threads prints exactly so, then the ones whose people are
# exactly the names, then for read the one that includes them all. send never takes a conversation that includes others too, so a name
# alone never reaches a group. read reads every conversation that fits exactly, and send and picture need one.
function Resolve-Conversation([string]$given) {
  $exact = @($script:conversations | Where-Object { $_.Label -eq $given })
  if ($exact.Count) { return $exact }
  $names = @(Split-List $given ',' 'the conversation')
  $repeated = @($names | Group-Object | Where-Object { $_.Count -gt 1 })
  if ($repeated.Count) { Fail "`"$($repeated[0].Name)`" is named twice in the conversation." }
  if ($Command -ne 'send') { $names = @(Resolve-Numbers $names) }
  $including = @($script:conversations | Where-Object { Test-Includes $_ $names })
  $fits = @($including | Where-Object { Test-Exactly $_ $names })
  if (-not $fits.Count -and $Command -eq 'read') {
    if ($including.Count -gt 1) { Fail ("`"$given`" is in $($including.Count) conversations, and none has exactly those people. Pass one as threads prints it:`n  " + (($including | ForEach-Object { $_.Label }) -join "`n  ")) }
    $fits = $including
  }
  if ($fits.Count -gt 1 -and $Command -ne 'read') {
    Fail ("`"$given`" fits $($fits.Count) conversations. Pass one as threads prints it:`n  " + (($fits | ForEach-Object { $_.Label }) -join "`n  "))
  }
  $fits
}

if ($Command -eq 'send') {
  $target = @(Resolve-Conversation $positional[0])
  $target = if ($target.Count) { $target[0] } else { $null }
  $names = @(Split-List $positional ',' 'the conversation')
} else {
  $targets = New-Object System.Collections.Generic.List[object]
  foreach ($given_ in $positional) {
    $fits = @(Resolve-Conversation $given_.Trim())
    if (-not $fits.Count) { Restore-View; Fail ("no conversation includes " + (Get-NotFound $given_.Trim())) }
    foreach ($f in $fits) { if (-not @($targets | Where-Object { $_.Key -eq $f.Key }).Count) { $targets.Add($f) } }
  }
  # -From names that are numbers of saved contacts also stand for those contacts' names.
  $fromAlias = @{}
  foreach ($w in @($fromNames | Where-Object { Test-Number $_ })) { $fromAlias[$w] = @(Resolve-Numbers @($w))[0] }
  $script:returnTo = $null
}

if ($Command -eq 'picture') {
  $day = [datetime]::ParseExact($pictureId.Substring(0, 13), 'yyyyMMdd-HHmm', $us)
  $hit = $null
  foreach ($t in $targets) {
    [void](Open-Conversation $t)
    $pane = Wait-Step { Get-MessagePane } 8 "show the conversation's messages"
    $rows = @(Read-Pane $pane { param($r) $o = Get-Oldest $r; $o -and $o -lt $day })
    $hit = @(foreach ($m in $rows) { for ($k = 0; $k -lt $m.Pictures.Count; $k++) { if ($m.Pictures[$k] -eq $pictureId) { [pscustomobject]@{ Row = $m; Index = $k; Conversation = $t } } } }) | Select-Object -First 1
    if ($hit) { break }
  }
  if (-not $hit) {
    $minute = @($rows | Where-Object { $_.Time -and (Get-Minute $_.Time) -eq $day } | ForEach-Object { $_.Pictures } | Where-Object { $_ })
    $note = if ($minute.Count) { "That minute holds $(@($minute).Count): $($minute -join ', ')." } elseif ($script:reachedTop -and (Get-Oldest $rows) -and (Get-Oldest $rows) -gt $day) { 'The window no longer holds that minute, so the picture is only on the phone.' } else { 'That minute holds no picture.' }
    Fail "no picture $pictureId in `"$($targets[0].Label)`". $note"
  }
  # The rows are recycled as the pane scrolls, so the row is found again where the walk saw it, by its key.
  $paneScroll = Pattern $pane ([System.Windows.Automation.ScrollPattern])
  if ($paneScroll.Current.VerticallyScrollable) { $paneScroll.SetScrollPercent(-1, $hit.Row.At) }
  $item = Wait-Step {
    foreach ($r in $pane.FindAll($Scope::Children, $All)) { $label = Clean $r.Current.Name; if ($label.StartsWith('Message from ') -and (Get-RowKey $r $label) -eq $hit.Row.Key) { return $r } }
  } 3 'show the message with the picture again'
  $box = $item.FindFirst($Scope::Descendants, $attachCond)
  $images = @($box.FindAll($Scope::Descendants, $itemCond) | Where-Object { $_.FindFirst($Scope::Subtree, $imageCond) })
  if ($hit.Index -ge $images.Count) { Fail "the message with picture $pictureId changed in Phone Link while it was being found. Run again." }
  $picItem = $images[$hit.Index]
  (Pattern $picItem ([System.Windows.Automation.ScrollItemPattern])).ScrollIntoView()
  $image = $picItem.FindFirst($Scope::Subtree, $imageCond)
  if (-not $image) { $image = $picItem }
  # The picture is in place once its bounds stop moving.
  $script:lastRect = $null
  $rect = Wait-Step { $r = $image.Current.BoundingRectangle; if (-not $r.IsEmpty -and $script:lastRect -and $r -eq $script:lastRect) { $r } else { $script:lastRect = $r; Start-Sleep -Milliseconds 100; $null } } 3 'show the picture'
  $view = $pane.Current.BoundingRectangle
  $shown = [System.Windows.Rect]::Intersect($rect, $view)
  if ($shown.IsEmpty -or $shown.Width -lt 8 -or $shown.Height -lt 8) { Fail "Phone Link did not bring picture $pictureId into view. Run again." }
  $whole = [math]::Abs($shown.Height - $rect.Height) -lt 2 -and [math]::Abs($shown.Width - $rect.Width) -lt 2
  # The window draws itself into a bitmap, covered or not, and the picture is cut from it.
  $N = Use-Native
  Add-Type -AssemblyName System.Drawing
  $wr = New-Object PhoneTexts.Native+RECT
  [void]$N::GetWindowRect($windowHandle, [ref]$wr)
  $bitmap = New-Object System.Drawing.Bitmap ($wr.Right - $wr.Left), ($wr.Bottom - $wr.Top)
  $g = [System.Drawing.Graphics]::FromImage($bitmap)
  $hdc = $g.GetHdc()
  $drawn = $N::PrintWindow($windowHandle, $hdc, 2)
  $g.ReleaseHdc($hdc); $g.Dispose()
  if (-not $drawn) { $bitmap.Dispose(); Fail 'Phone Link did not draw its window for the picture to be cut from. Run again.' }
  $crop = New-Object System.Drawing.Rectangle ([int][math]::Round($shown.X - $wr.Left)), ([int][math]::Round($shown.Y - $wr.Top)), ([int][math]::Round($shown.Width)), ([int][math]::Round($shown.Height))
  $crop = [System.Drawing.Rectangle]::Intersect($crop, (New-Object System.Drawing.Rectangle 0, 0, $bitmap.Width, $bitmap.Height))
  $picture = $bitmap.Clone($crop, $bitmap.PixelFormat)
  $bitmap.Dispose()
  if (-not (Test-Path -LiteralPath $outDir)) { [void](New-Item -ItemType Directory -Path $outDir -Force) }
  $safe = ($hit.Conversation.Label -replace '[\\/:*?"<>|]', '_')
  if ($safe.Length -gt 60) { $safe = $safe.Substring(0, 60).TrimEnd() }
  $path = Join-Path $outDir "$safe $pictureId.png"
  $picture.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $picture.Dispose()
  $from = $hit.Row
  Write-Output $path
  $part = if ($whole) { '' } else { ' The picture is taller than the window, so this is the part it shows.' }
  Write-Output "$(Format-Time $from.Time) | $($from.From): a preview at the size Phone Link shows it, $($crop.Width)x$($crop.Height) pixels, not the original file.$part"
  Restore-Window
  exit 0
}

if ($Command -eq 'send') {
  function Get-Staged { $h = $win.FindFirst($Scope::Descendants, (ById 'ImagePreviewScrollHost')); if ($h) { @($h.FindAll($Scope::Descendants, (Cond $AE::ControlTypeProperty $CT::Button)) | Where-Object { $_.Current.Name -like 'Remove image*' }) } else { @() } }
  $N = Use-Native
  # Phone Link's file picker is a standard Open dialog owned by its window, answered with window messages, with no keystrokes.
  $WM_SETTEXT = 0x000C; $WM_GETTEXT = 0x000D; $WM_COMMAND = 0x0111; $IDOK = 1; $IDCANCEL = 2; $GW_OWNER = 4
  function Find-Picker {
    $script:picker = [System.IntPtr]::Zero
    [void]$N::EnumWindows({ param($h, $l)
        $c = New-Object System.Text.StringBuilder 64; [void]$N::GetClassName($h, $c, 64)
        if ($c.ToString() -eq '#32770' -and $N::IsWindowVisible($h) -and $N::GetWindow($h, $GW_OWNER) -eq $windowHandle) { $script:picker = $h }
        $true }, [System.IntPtr]::Zero)
    if ($script:picker -ne [System.IntPtr]::Zero) { $script:picker }
  }
  # On a failure after typing, the message box is emptied so nothing half-made is left for a later Send.
  # Returns whether the box ended up empty.
  # It touches only the conversation it typed into, and never throws.
  function Clear-Compose {
    $script:composed = $false
    try {
      $dialog = Find-Picker
      if ($dialog) {
        [void]$N::PostMessage($dialog, $WM_COMMAND, [System.IntPtr]$IDCANCEL, [System.IntPtr]::Zero)
        if (-not (Wait-For { -not $N::IsWindow($dialog) } 10)) { return $false }
      }
      if (-not (Test-Recipients)) { return $false }
      for ($k = 0; $k -lt 20; $k++) {
        $staged = @(Get-Staged)
        if (-not $staged.Count) { break }
        (Pattern $staged[0] ([System.Windows.Automation.InvokePattern])).Invoke()
        [void](Wait-For { @(Get-Staged).Count -lt $staged.Count } 2)
      }
      $i = Get-Input
      if (-not $i -or -not (Test-Recipients)) { return $false }
      (Pattern $i ([System.Windows.Automation.ValuePattern])).SetValue('')
      return [bool](Wait-For { $i = Get-Input; $i -and -not (Pattern $i ([System.Windows.Automation.ValuePattern])).Current.Value -and -not @(Get-Staged).Count } 2)
    } catch { return $false }
  }
  # Who the message goes to, checked again right before Send.
  function Test-Recipients {
    if ($target) { return [bool](Get-ConversationInput $target) }
    $who = $script:recipients -join ', '
    # A new message to people who already have a conversation turns into that conversation.
    if (Get-ConversationInput ([pscustomobject]@{ Participants = $who })) { return $true }
    # Once text is typed, a new message folds its recipients into the box's label.
    $now = @(Get-Chips)
    if (-not $now.Count) { $i = Get-Input; return [bool]($i -and (Get-InputConversation $i) -eq "New conversation with $who.") }
    ($now -join "`n") -eq ($script:recipients -join "`n")
  }
  if ($target) {
    $box = Open-Conversation $target
    $heading = $target.Label
  } else {
    # No conversation has these people yet, so a new message names each one in the To box.
    (Pattern ($win.FindFirst($Scope::Descendants, (ById 'NewMessageButton'))) ([System.Windows.Automation.InvokePattern])).Invoke()
    $suggestBox = Wait-Step { $win.FindFirst($Scope::Descendants, (ById 'ContactSuggestionsBox')) } 5 'open a new message'
    $to = $suggestBox.FindFirst($Scope::Descendants, (Cond $AE::ControlTypeProperty $CT::Edit))
    if (@(Get-Chips).Count) { Fail "Phone Link's new message already has recipients. Clear it in Phone Link first." }
    $script:addingChips = $true
    $chosen = 0
    foreach ($name in $names) {
      (Pattern $to ([System.Windows.Automation.ValuePattern])).SetValue($name)
      # The list fills in as Phone Link searches, so it is used once two reads agree.
      $script:lastNames = ''
      $items = @(Wait-For {
          $l = $win.FindFirst($Scope::Descendants, (ById 'SuggestionsList'))
          if ($l) {
            $f = @($l.FindAll($Scope::Children, $itemCond))
            $names_ = (@($f | ForEach-Object { Clean $_.Current.Name }) -join "`n")
            if ($f.Count -and $names_ -eq $script:lastNames) { , $f } else { $script:lastNames = $names_; Start-Sleep -Milliseconds 100 }
          }
        } 6)
      # A contact suggestion shows the contact's name and then its number with the number's kind.
      $contacts = @(foreach ($item in $items) {
          $parts = @($item.FindAll($Scope::Descendants, (Cond $AE::ControlTypeProperty $CT::Text)) | ForEach-Object { Clean $_.Current.Name })
          if ($parts.Count -ge 2 -and (Get-Digits $parts[1]).Length -ge 7) { [pscustomobject]@{ Item = $item; Name = $parts[0]; Number = $parts[1] } }
        })
      $digits = Get-Digits $name
      $isNumber = Test-Number $name
      $fits = @(if ($isNumber) {
          $contacts | Where-Object { (Get-Digits $_.Number).EndsWith($digits) -or $digits.EndsWith((Get-Digits $_.Number)) }
        } else {
          $contacts | Where-Object { $_.Name.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0 }
        })
      $expect = $null
      if ($fits.Count -eq 1) { $expect = $fits[0].Name; (Pattern $fits[0].Item ([System.Windows.Automation.InvokePattern])).Invoke() }
      elseif ($fits.Count -gt 1) {
        Fail ("`"$name`" fits $($fits.Count) contacts. Pass the number instead:`n  " + (($fits | ForEach-Object { "$($_.Name), $($_.Number)" }) -join "`n  "))
      } elseif ($isNumber) {
        (Pattern $suggestBox ([System.Windows.Automation.InvokePattern])).Invoke()
      } else { Fail ("no conversation or contact matches " + (Get-NotFound $name).Replace('Run threads to see the conversations.', 'Run threads to see the conversations, or pass a phone number.')) }
      $chosen++
      # Each step adds exactly one chip, the one asked for, and leaves the earlier ones as they were.
      $now = @(Wait-For { $r = @(Get-Chips); if ($r.Count -ge $chosen) { , $r } } 4)
      if ($now.Count -ne $chosen) { Fail "Phone Link did not take `"$name`" as the only new recipient." }
      if ($chosen -gt 1 -and (($now[0..($chosen - 2)] -join "`n") -ne ($script:recipients -join "`n"))) { Fail 'the recipients changed in Phone Link while they were being added.' }
      $added = $now[-1]
      $tail = $digits.Substring([math]::Max(0, $digits.Length - 10))
      $right = if ($expect) { $added -eq $expect } else { $isNumber -and (Get-Digits $added).EndsWith($tail) }
      if (-not $right) {
        Fail "Phone Link took `"$added`" as the recipient for `"$name`"."
      }
      $script:recipients = $now
    }
    $script:addingChips = $false
    $box = Get-Input
    $heading = $script:recipients -join ', '
  }

  $boxValue = Pattern $box ([System.Windows.Automation.ValuePattern])
  if ($boxValue.Current.Value -or @(Get-Staged).Count) { Fail "Phone Link's message box for this conversation already holds an unsent message. Send or clear it in Phone Link first." }
  $script:check = "Check with read `"$heading`" -From me -Last 3 before sending it again."

  # Phone Link takes only so many pictures in one message, and its attach button turns off once the message is full,
  # so pictures beyond that go out in further messages, the text with the first.
  $queue = New-Object System.Collections.Generic.List[string]
  foreach ($f in $files) { $queue.Add($f) }
  $first = $true
  $shownRows = New-Object System.Collections.Generic.List[object]
  while ($first -or $queue.Count) {
    $script:composed = $true
    $staged = New-Object System.Collections.Generic.List[string]
    while ($queue.Count) {
      $file = $queue[0]
      $attachButton = $win.FindFirst($Scope::Descendants, (ById 'AttachImageButton'))
      if (-not $attachButton.Current.IsEnabled) {
        $attachButton = Wait-For { $b = $win.FindFirst($Scope::Descendants, (ById 'AttachImageButton')); if ($b.Current.IsEnabled) { $b } } $(if ($staged.Count) { 1.5 } else { 5 })
        if (-not $attachButton) {
          if ($staged.Count) { break }
          Fail "Phone Link's attach button stayed off, so no picture could be added."
        }
      }
      if (-not $win.FindFirst($Scope::Descendants, (ById 'BrowseButton'))) {
        # The button can turn off between the check and the press once the message is full.
        try { (Pattern $attachButton ([System.Windows.Automation.TogglePattern])).Toggle() }
        catch [System.Windows.Automation.ElementNotEnabledException] { if ($staged.Count) { break }; Fail "Phone Link's attach button turned off, so no picture could be added." }
      }
      $browse = Wait-Step { $win.FindFirst($Scope::Descendants, (ById 'BrowseButton')) } 5 "show 'Browse this PC' under its attach button"
      (Pattern $browse ([System.Windows.Automation.InvokePattern])).Invoke()
      $dialog = Wait-Step { Find-Picker } 15 'open its file picker'
      $combo = $N::GetDlgItem($dialog, 1148)
      $script:edit = [System.IntPtr]::Zero
      if ($combo -ne [System.IntPtr]::Zero) {
        [void]$N::EnumChildWindows($combo, { param($c, $l) $k = New-Object System.Text.StringBuilder 16; [void]$N::GetClassName($c, $k, 16); if ($k.ToString() -eq 'Edit') { $script:edit = $c; return $false }; $true }, [System.IntPtr]::Zero)
      }
      $r = [System.IntPtr]::Zero
      $read = New-Object System.Text.StringBuilder 2048
      if ($script:edit -eq [System.IntPtr]::Zero -or
          $N::SendText($script:edit, $WM_SETTEXT, [System.IntPtr]::Zero, $file, 2, 2000, [ref]$r) -eq [System.IntPtr]::Zero -or
          $N::ReadText($script:edit, $WM_GETTEXT, [System.IntPtr]2048, $read, 2, 2000, [ref]$r) -eq [System.IntPtr]::Zero -or $read.ToString() -ne $file) {
        [void]$N::PostMessage($dialog, $WM_COMMAND, [System.IntPtr]$IDCANCEL, [System.IntPtr]::Zero)
        Fail 'the file picker did not take the path. Run again.'
      }
      [void]$N::PostMessage($dialog, $WM_COMMAND, [System.IntPtr]$IDOK, [System.IntPtr]::Zero)
      # A file on the phone is downloaded when the picker opens it, which can take a while.
      if (-not (Wait-For { -not $N::IsWindow($dialog) } 60)) {
        [void]$N::PostMessage($dialog, $WM_COMMAND, [System.IntPtr]$IDCANCEL, [System.IntPtr]::Zero)
        Fail "the file picker did not accept `"$file`"."
      }
      $count = $staged.Count + 1
      [void](Wait-Step { @(Get-Staged).Count -ge $count } 15 "attach `"$file`"")
      $staged.Add($file); $queue.RemoveAt(0)
    }
    if ($Draft -and $queue.Count) { Fail "Phone Link takes $($staged.Count) pictures in one message, so a draft holds no more. Draft fewer pictures, or send without -Draft." }

    if (-not (Test-Recipients)) { Fail 'the conversation changed in Phone Link while the message was being made.' }
    $thisText = if ($first) { $Text } else { '' }
    if ($thisText) {
      $boxValue.SetValue($thisText)
      [void](Wait-Step { ($boxValue.Current.Value -replace '\r\n?', "`n") -eq ($thisText -replace '\r\n?', "`n") } 3 'take the text in its message box')
    }

    if ($Draft) {
      $script:composed = $false
      $script:minimizedWindow = $null
      Start-Process explorer.exe 'shell:AppsFolder\Microsoft.YourPhone_8wekyb3d8bbwe!App'
      Write-Output "drafted for $heading, not sent. It waits in Phone Link's message box for the user to press Send."
      exit 0
    }

    # Messages already showing before Send, so the new one is told apart from older ones with the same text.
    $pane = Get-MessagePane
    $before = @{}
    if ($pane) { foreach ($item in $pane.FindAll($Scope::Children, $All)) { $label = Clean $item.Current.Name; $before[(Get-RowKey $item $label)] = $true } }
    $sendButton = $win.FindFirst($Scope::Descendants, (ById 'SendMessageButton'))
    if (-not $sendButton.Current.IsEnabled) { Fail "Phone Link's Send button is not available for this message." }
    if (-not (Test-Recipients)) { Fail 'the conversation changed in Phone Link before Send.' }
    $sentAt = Get-Minute (Get-Date)
    $parts = @(if ($thisText) { 'the text' }) + @($staged | ForEach-Object { [IO.Path]::GetFileName($_) })
    $script:unsentParts = @($queue | ForEach-Object { [IO.Path]::GetFileName($_) })
    $script:sendPressed = $true
    (Pattern $sendButton ([System.Windows.Automation.InvokePattern])).Invoke()
    $script:composed = $false

    # A new message turns into its conversation on Send, with a new message box, so the box is found again each time.
    $taken = Wait-For {
      if (-not (Find-Window)) { return 'closed' }
      $i = Get-Input
      if ($i -and -not (Pattern $i ([System.Windows.Automation.ValuePattern])).Current.Value -and -not @(Get-Staged).Count) { 'taken' }
    } 15
    if ($taken -eq 'closed') { $script:minimizedWindow = $null; Fail "Phone Link closed while sending, so the message may have gone out. $($script:check)" }
    if (-not $taken) { Fail "Phone Link kept the message in its box after Send, so it may still go out. Look at Phone Link. $($script:check)" }

    # The conversation shows the message once Phone Link has handed it to the phone. A message is shown when new rows from me,
    # from the send minute on, hold its text and at least as many pictures as were attached, whether in one row or several.
    $wantText = ($thisText -replace '\r\n?', "`n").Trim()
    $script:hit = $null
    $done = Wait-For {
      $p = Get-MessagePane
      if ($p) {
        $ps = Pattern $p ([System.Windows.Automation.ScrollPattern])
        if ($ps.Current.VerticallyScrollable) { $ps.SetScrollPercent(-1, 100) }
        $new = @(foreach ($item in $p.FindAll($Scope::Children, $All)) {
            $label = Clean $item.Current.Name
            if (-not $label.StartsWith('Message from you')) { continue }
            $key = Get-RowKey $item $label
            if ($before.ContainsKey($key)) { continue }
            $m = Read-Row $item $label
            if ($m.Time -and $m.Time -lt $sentAt) { continue }
            $m
          })
        $sameText = { param($m) ($m.Text -replace '\r\n?', "`n").Trim() -eq $wantText }
        $textRows = @($new | Where-Object { $wantText -and (& $sameText $_) })
        # Picture rows count only while pictures were attached, and only those with no other text.
        $mine = @($new | Where-Object { ($wantText -and (& $sameText $_)) -or ($staged.Count -and @($_.Attachments | Where-Object { $_.Image }).Count -and (-not $_.Text -or (& $sameText $_))) })
        $pictures = @($mine | ForEach-Object { $_.Attachments } | Where-Object { $_.Image }).Count
        if ((-not $wantText -or $textRows.Count) -and $pictures -ge $staged.Count -and $mine.Count) {
          $script:hit = $mine
          if (-not @($mine | Where-Object { -not $_.Status.StartsWith('Sent') }).Count) { , $mine }
        }
      }
    } 30
    if (-not $done -and $script:hit) {
      $status = @($script:hit | Where-Object { -not $_.Status.StartsWith('Sent') } | ForEach-Object { $_.Status }) | Select-Object -First 1
      if ($status) { Fail "Phone Link shows the message as `"$status`", not sent, though it may still go out. $($script:check)" }
    }
    if (-not $done) { Fail "Phone Link took the message but has not shown it as sent yet. Wait a minute, then $($script:check.Substring(0,1).ToLower() + $script:check.Substring(1))" }
    foreach ($m in $done) { $shownRows.Add($m) }
    $script:sendPressed = $false
    $script:sentParts += ($parts -join ', ')
    $first = $false
  }
  Write-Output "sent to $heading"
  foreach ($m in $shownRows) { Write-Output (Format-Line $m) }
  Restore-Window
  exit 0
}

# read: each conversation under its heading, oldest first. The walk stops once the bound or the count is reached, and a count also takes
# the rest of the minute it reaches into, so picture ids count every picture in that minute.
$onlyCount = $Last -gt 0 -and -not $fromNames.Count -and -not $pattern -and -not $untilAt
$enough = {
  param($r)
  $oldest = Get-Oldest $r
  if ($sinceAt -and $oldest -and $oldest -lt $sinceAt) { return $true }
  if ($onlyCount -and -not $sinceAt -and $r.Count -gt $Last) {
    $edge = $r[$r.Count - $Last].Time
    if ($edge -and $r[0].Time -and (Get-Minute $r[0].Time) -lt (Get-Minute $edge)) { return $true }
  }
  $false
}
function Test-Sender($m) {
  foreach ($w in $fromNames) {
    if ($w -eq 'me') { if ($m.Own) { return $true } }
    elseif ($w -eq 'me (not sent)') { if ($m.Unsent) { return $true } }
    elseif (-not $m.Own -and ((Test-Person $w $m.From) -or ($fromAlias[$w] -and (Test-Person $fromAlias[$w] $m.From)))) { return $true }
  }
  return $false
}
$firstHeading = $true
foreach ($target in $targets) {
  [void](Open-Conversation $target)
  $pane = Wait-Step { Get-MessagePane } 8 "show the conversation's messages"
  $rows = @(Read-Pane $pane $enough)

  # Sorted by time, keeping the pane's order within a minute.
  for ($k = 0; $k -lt $rows.Count; $k++) { $rows[$k] | Add-Member -NotePropertyName Order -NotePropertyValue $k }
  $messages = @($rows | Sort-Object @{ Expression = { if ($_.Time) { $_.Time } else { [datetime]::MaxValue } } }, Order)
  $inBounds = @($messages | Where-Object { (-not $sinceAt -or ($_.Time -and $_.Time -ge $sinceAt)) -and (-not $untilAt -or ($_.Time -and $_.Time -lt $untilAt)) })
  foreach ($w in $fromNames) {
    if ($w -in 'me', 'me (not sent)') { continue }
    $known = @($target.People) + @($messages | Where-Object { -not $_.Own } | ForEach-Object { $_.From })
    if (-not ($known | Where-Object { (Test-Person $w $_) -or ($fromAlias[$w] -and (Test-Person $fromAlias[$w] $_)) })) { [Console]::Error.WriteLine("note: no one in `"$($target.Label)`" matches `"$w`".") }
  }
  $passing = @($inBounds | Where-Object { (-not $fromNames.Count -or (Test-Sender $_)) -and (-not $pattern -or $pattern.IsMatch((Get-Label $_))) })
  $shown = @(if ($Last -gt 0 -and $passing.Count -gt $Last) { $passing[($passing.Count - $Last)..($passing.Count - 1)] } else { $passing })

  if (-not $Json) {
    if (-not $firstHeading) { Write-Output '' }
    Write-Output "conversation: $($target.Label)"
  }
  $firstHeading = $false
  foreach ($m in $shown) {
    if ($Json) {
      $iso = if ($m.Time) { ([datetimeoffset]$m.Time).ToString('yyyy-MM-ddTHH:mm:sszzz', $us) } else { $null }
      [pscustomobject]@{ conversation = $target.Label; time = $iso; from = $m.From; text = $m.Text; attachments = @($m.Attachments | ForEach-Object { if ($_.Image) { 'image' } else { 'attachment' } }); pictures = @($m.Pictures | Where-Object { $_ }) } | ConvertTo-Json -Compress
    } else { Format-Line $m }
  }
  if (-not $Json) {
    if (-not $script:reachedTop -and -not $sinceAt) { Write-Output "the newest $($shown.Count) messages shown" }
    else {
      $trimmed = if ($shown.Count -lt $passing.Count -and $passing.Count -lt $inBounds.Count) { ", the newest of $($passing.Count) that match" } else { '' }
      Write-Output "$($shown.Count) of $($inBounds.Count) messages shown$trimmed"
    }
  }
  $oldest = Get-Oldest $rows
  if ($oldest -and $script:reachedTop -and (-not $sinceAt -or $sinceAt -lt $oldest)) {
    [Console]::Error.WriteLine("note: the window holds `"$($target.Label)`" from $(Format-Time $oldest) on. Anything older is only on the phone.")
  }
}
Restore-Window
