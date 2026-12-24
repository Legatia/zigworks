# What Windows' own speech recognition makes of sound files, so that
# "can the words be understood" is measured and not heard. Nothing is played:
# the recogniser reads each file.
#   powershell -File hear.ps1 -Dir DIR -Sentences sentences.txt -Out OUT.tsv
# For each DIR\*.wav it writes one line to OUT.tsv:
#   the file, which of the sentences it took the sound for (their number in
#   sentences.txt, counted from 0, or -1 for none) with how sure it was,
#   and what it wrote down when it was free to write anything.
param([string]$Dir, [string]$Sentences, [string]$Out, [string]$Culture = "en-GB")
Add-Type -AssemblyName System.Speech
$ErrorActionPreference = "Stop"
# (not $culture: PowerShell takes that for the same name as the parameter, which is text)
$tongue = New-Object System.Globalization.CultureInfo $Culture
$lines = [IO.File]::ReadAllLines($Sentences) | Where-Object { $_.Trim() -ne "" }
$plain = @($lines | ForEach-Object { ($_ -replace "[^A-Za-z' ]", "").Trim() })
$choices = New-Object System.Speech.Recognition.Choices
$choices.Add([string[]]$plain)
$gb = New-Object System.Speech.Recognition.GrammarBuilder
$gb.Culture = $tongue
$gb.Append($choices)
$known = New-Object System.Speech.Recognition.SpeechRecognitionEngine $tongue
$known.LoadGrammar((New-Object System.Speech.Recognition.Grammar $gb))
$free = New-Object System.Speech.Recognition.SpeechRecognitionEngine $tongue
$free.LoadGrammar((New-Object System.Speech.Recognition.DictationGrammar))
$rows = New-Object System.Collections.Generic.List[string]
foreach ($f in (Get-ChildItem -Path $Dir -Filter *.wav | Sort-Object Name)) {
    $known.SetInputToWaveFile($f.FullName)
    $r = $known.Recognize()
    $which = -1; $sure = 0.0
    if ($r -ne $null) { $which = [Array]::IndexOf($plain, $r.Text); $sure = $r.Confidence }
    try { $known.SetInputToNull() } catch { }
    $free.SetInputToWaveFile($f.FullName)
    $text = ""
    # a sentence can come in several pieces; when the file is at its end the recogniser has no input left and says so
    while ($true) {
        try { $d = $free.Recognize() } catch { break }
        if ($d -eq $null) { break }
        $text = ($text + " " + $d.Text).Trim()
    }
    try { $free.SetInputToNull() } catch { }
    $rows.Add(("{0}`t{1}`t{2:F3}`t{3}" -f $f.Name, $which, $sure, $text))
}
[IO.File]::WriteAllLines($Out, $rows)
"{0}: {1} files heard" -f $Dir, $rows.Count
