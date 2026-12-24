# When each word of a recording is said, found by Windows' own speech
# recognition. For recordings of a person: a built-in voice reports it as it
# speaks (say-into-files.ps1), a person does not. Nothing is played: the
# recogniser reads each file. For Windows PowerShell 5.1, which has System.Speech:
#   powershell -File word-times.ps1 -Dir DIR [-Out DIR2] [-Culture en-GB]
# DIR holds NAME.wav and NAME.txt, whose first line is what is said. The
# recogniser is told that sentence and nothing else, and says where in the
# sound it finds each of its words. NAME.txt is then written (into DIR2 if
# given, else anew where it is): the sentence, and a line for each word, its
# start and its end in seconds and the word, with tabs between, which is what
# `mediatoros voice --recordings DIR` reads. A recording in which the
# recogniser does not find the sentence is named and gets no file.
param([string]$Dir, [string]$Out = "", [string]$Culture = "en-GB")
Add-Type -AssemblyName System.Speech
$ErrorActionPreference = "Stop"
if ($Out -eq "") { $Out = $Dir }
New-Item -ItemType Directory -Force $Out | Out-Null
# (not $culture: PowerShell takes that for the same name as the parameter, which is text)
$tongue = New-Object System.Globalization.CultureInfo $Culture
$has = @([System.Speech.Recognition.SpeechRecognitionEngine]::InstalledRecognizers() | ForEach-Object { $_.Culture.Name })
if ($has -notcontains $tongue.Name) {
    "Windows has no speech recognition for {0} here; it has: {1} (give one with -Culture)" -f $tongue.Name, ($has -join ", ")
    exit 1
}
$engine = New-Object System.Speech.Recognition.SpeechRecognitionEngine $tongue
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$found = 0; $not = New-Object System.Collections.Generic.List[string]
foreach ($f in (Get-ChildItem -Path $Dir -Filter *.wav | Sort-Object Name)) {
    $txt = [IO.Path]::ChangeExtension($f.FullName, ".txt")
    if (-not (Test-Path $txt)) { $not.Add($f.Name + " (no .txt beside it)"); continue }
    $text = ([IO.File]::ReadAllLines($txt, [System.Text.Encoding]::UTF8) | Select-Object -First 1).Trim()
    $words = @($text -split '\s+' | Where-Object { $_ -ne "" })
    # the recogniser is given the words without their commas and full stops
    $plain = @($words | ForEach-Object { ($_ -replace "[^\p{L}\p{Nd}']", "") })
    if ($words.Count -eq 0 -or ($plain | Where-Object { $_ -eq "" })) { $not.Add($f.Name + " (a word of its text has no letters)"); continue }
    $gb = New-Object System.Speech.Recognition.GrammarBuilder
    $gb.Culture = $tongue
    $gb.Append(($plain -join " "))
    $engine.UnloadAllGrammars()
    $engine.LoadGrammar((New-Object System.Speech.Recognition.Grammar $gb))
    $engine.SetInputToWaveFile($f.FullName)
    $r = $null
    try { $r = $engine.Recognize() } catch { }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($text)
    if ($r -ne $null -and $r.Words.Count -eq $words.Count) {
        for ($i = 0; $i -lt $words.Count; $i++) {
            $a = $r.GetAudioForWordRange($r.Words[$i], $r.Words[$i])
            # where the word is in what was recognised, which itself starts some way into the file
            $start = $r.Audio.AudioPosition.TotalSeconds + $a.AudioPosition.TotalSeconds
            $lines.Add(($start.ToString("F3", $inv) + "`t" + ($start + $a.Duration.TotalSeconds).ToString("F3", $inv) + "`t" + $words[$i]))
        }
    }
    try { $engine.SetInputToNull() } catch { }
    if ($lines.Count -ne $words.Count + 1) { $not.Add($f.Name); continue }
    [IO.File]::WriteAllLines((Join-Path $Out ($f.BaseName + ".txt")), $lines, (New-Object System.Text.UTF8Encoding $false))
    $found++
}
"{0}: the words of {1} recordings found" -f $Dir, $found
if ($not.Count -gt 0) { "not found in {0}: {1}" -f $not.Count, ($not -join ", ") }
