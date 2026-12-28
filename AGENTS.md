# BlobJager

A PowerShell script with a small window that backs up the files of one Windows PC to an Azure Storage Account blob container.

- Scope, decided by the owner: files only, one PC. No permissions, databases, disk images, other clouds or central overview.

- Users: external, this is a public MIT project. Data in this repository: Public only. Runs on: the user's Windows device.

## Commands
- Verify everything (run before every commit): `./verify.sh` on Linux, `./build.ps1` on Windows
- After changing a shell script or workflow: `./scan.sh` (Linux)
- Are the pinned tools current? `./check-versions.sh`; CI runs it every Monday

## Conventions
- Everything here is public: no internal host names, tenant or subscription IDs, real names or work email addresses.
- The author is BitJager in the license, manifest and docs.
- Code must run on Windows PowerShell 5.1 as well as PowerShell 7.
- Keep it simple: setup is three steps and one button. A new option needs a default that is right for most people, and never
  becomes an extra step.
- The colours of the window are in `Get-Colors`: blue for actions, one filled button per window, orange only as an accent. No
  company names or logos.
- The tool is one script, `src/BlobJager.ps1`, so users need nothing else and the update can swap it in one step.
- The script only starts when it is not dot-sourced; tests load its functions through `tests/Load.ps1`.
- The release zip must stay `BlobJager-<version>.zip` with a `BlobJager` folder inside: installed copies look for exactly
  that when they update.
- The scheduled task runs as SYSTEM: anything it runs must be where only administrators can write.
- The blob layout and manifest format must stay readable, or old backups can't be restored.
- All file access goes through `Get-Win32Path` (long paths, odd names). The tests replace it to simulate a drive on Linux.
- Files that must survive a power cut are written with `Write-FileSafely` or `Complete-File`.
- Encryption is optional and off by default: the user decides. Wherever it can be turned on, say that a lost password means
  lost backups. Never fall back to unencrypted when the key can't be read.
- The restore test compares with the original on disk, because Azure's checksum says nothing after somebody overwrote a file.
  Only a wrong file is a failure; a test that can't finish is not.
- The alarm must also work when the PC is dead, so it depends on silence. Never send anything about the files or the backup.
- The encrypted format is described above `New-RandomBytes` in the script. Old backups must stay readable: a new format gets a
  new marker instead of `BJE1`.

## Release
- Raise `$AppVersion` in a pull request, merge, then tag the merge commit `v<version>`. `release.yml` does the rest.

- Published releases are immutable: a mistake needs a new version.

## Pitfalls
- Dependabot updates the actions and `tests/emulator`. A tool pinned anywhere else needs a line in `check-versions.sh`.
- CodeQL and zizmor only read the workflows; neither knows PowerShell. Review `src` by hand for security.
- `azure-setup.sh` creates accounts, which the emulator can't: `tests/azure-setup.test.sh` fakes those commands and, with
  `BLOBJAGER_TEST_AZURITE=1`, runs the container, policy and URL commands for real. After changing how it creates the
  account, run it once in a real Cloud Shell.
- CI keeps pictures of the window as artifacts. Look at them after changing the layout.
- Without `BLOBJAGER_TEST_AZURITE=1` and Azurite on port 10000, the backup and restore tests are skipped. CI sets it on
  Windows.
- A function that returns `, $array` gives one object to a pipeline. Assign it or put it in parentheses first.
- Verification on Linux can't show Windows behaviour (VSS, ACLs, locked files, Task Scheduler). CI also runs on Windows
  Server 2022 and 2025; test on a real Windows workstation before a release.
- CI runs on GitHub-hosted runners only. Never point a workflow here at a self-hosted runner, use
  `pull_request_target`, or give a pull request workflow secrets: anybody can open a pull request from a fork.

## Done means
- For backup changes: a file backed up from Windows is restored from the container and its hash matches the original.
