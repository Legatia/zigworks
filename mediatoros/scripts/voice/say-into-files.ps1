# Lets a voice that Windows has built in say each line of a text file into a
# sound file of its own, and writes down where in the sound each word starts.
# Nothing is played: the voice speaks into the file. For Windows PowerShell 5.1,
# which has System.Speech:
#   powershell -File say-into-files.ps1 -Voice "Microsoft Hazel Desktop" -Sentences sentences.txt -Out DIR
# writes DIR\000.wav (16 kHz) and DIR\000.txt (the sentence, then a line for
# each word: where it starts in seconds, a tab, and the word). That is a folder
# of recordings as `mediatoros voice --recordings DIR` reads one.
param([string]$Voice, [string]$Sentences, [string]$Out)
Add-Type -AssemblyName System.Speech
Add-Type -ReferencedAssemblies System.Speech -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Speech.Synthesis;
using System.Speech.AudioFormat;
public static class Say {
    public static string[] Into(string voice, string text, string path) {
        var marks = new List<string>();
        var starts = new List<double>();
        var places = new List<int>();
        using (var s = new SpeechSynthesizer()) {
            s.SelectVoice(voice);
            // 16 kHz is what these voices speak in. Into a file of another rate, the places
            // reported for the words come out stretched (by 22050/16000 into the 22 kHz default).
            s.SetOutputToWaveFile(path, new SpeechAudioFormatInfo(16000, AudioBitsPerSample.Sixteen, AudioChannel.Mono));
            s.SpeakProgress += (o, e) => { starts.Add(e.AudioPosition.TotalSeconds); places.Add(e.CharacterPosition); };
            s.Speak(text);
            s.SetOutputToNull();
        }
        // a word is the text from where it starts to where the next does: with the comma or full stop after it
        for (int i = 0; i < places.Count; i++) {
            int upto = i + 1 < places.Count ? places[i + 1] : text.Length;
            marks.Add(starts[i].ToString("F4", CultureInfo.InvariantCulture) + "\t" + text.Substring(places[i], upto - places[i]).Trim());
        }
        return marks.ToArray();
    }
}
"@
New-Item -ItemType Directory -Force $Out | Out-Null
$n = 0
foreach ($line in [System.IO.File]::ReadAllLines($Sentences, [System.Text.Encoding]::UTF8)) {
    if ($line.Trim() -eq '') { continue }
    $name = '{0:D3}' -f $n
    $marks = [Say]::Into($Voice, $line, (Join-Path $Out "$name.wav"))
    [System.IO.File]::WriteAllLines((Join-Path $Out "$name.txt"), @($line) + $marks, (New-Object System.Text.UTF8Encoding $false))
    $n++
}
"$n lines said by $Voice into $Out"
