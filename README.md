# Phone Link Skill

An Agent Skill that lets an agent running on a Windows computer use the Android phone paired through Microsoft Phone Link: read and send its text and chat messages, pictures included, look at a picture someone texted, look up a contact's phone numbers, find its photos and files through File Explorer's mobile device folder, and copy a file onto it.

## How it works

The skill's script works the Phone Link window through Windows UI Automation, programmatically, with no keystrokes or mouse. It lists conversations by participant, prints the messages of one or several conversations with filters for time, sender, and text, sends or drafts a message with images attached, saves a texted picture by having the window draw itself into an image, and looks up contacts. The phone's photos and files need no script.

## Files

- `SKILL.md` covers when the skill applies, how to run the script, how to send, pictures, contacts, the phone's folders, the privacy rules, and the gotchas.
- `scripts/phone-texts.ps1` lists conversations, reads messages, sends them, saves pictures, and looks up contacts through the Phone Link window.
- `AGENTS.md` is the maintenance contract for editing this skill.

## Running the script

Needs Windows 11, Phone Link paired with an Android phone, and Windows PowerShell. Run it from the skill's folder:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File '<skill-root>\scripts\phone-texts.ps1' <command> [options]
```

Or, without the skill's files on disk, fetch it from this repository and run it, which needs network access:

```powershell
$s = Join-Path $env:TEMP "phone-texts-$([guid]::NewGuid()).ps1"; Invoke-RestMethod 'https://raw.githubusercontent.com/LeeorNahum/phone-link-skill/main/scripts/phone-texts.ps1' -OutFile $s -ErrorAction Stop; powershell -NoProfile -ExecutionPolicy Bypass -File $s <command> [options]
```

Run it with `help` for the commands.

## Install

```bash
git submodule add https://github.com/LeeorNahum/phone-link-skill.git .agents/skills/phone-link
```
