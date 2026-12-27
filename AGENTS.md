# BlobJager

A PowerShell module that backs up Windows Servers and Workstations to an Azure Storage Account blob container.

- Users: external, this is a public MIT project. Data in this repository: Public only. Runs on: the user's Windows device.

## Commands
- Verify everything (run before every commit): `./verify.sh` on Linux, `./build.ps1` on Windows

## Conventions
- Everything here is public: no internal host names, tenant or subscription IDs, real names or work email addresses.
- The author is BitJager in the license, manifest and docs.
- Code must run on Windows PowerShell 5.1 as well as PowerShell 7.
- A new command is one file in `src/BlobJager/Public`, plus its name in `FunctionsToExport` in the manifest.
- Backups are encrypted before upload, and the encryption key is never stored in Azure.
- Prefer Entra ID sign-in over storage account keys, with only the access the task needs.

## Pitfalls
- Verification on Linux can't show Windows behaviour (VSS, ACLs, locked files, Task Scheduler). CI also runs on Windows
  Server 2022 and 2025; test on a real Windows workstation before a release.
- CI runs on GitHub-hosted runners only. Never point a workflow here at a self-hosted runner, use
  `pull_request_target`, or give a pull request workflow secrets: anybody can open a pull request from a fork.

## Done means
- For backup changes: a file backed up from Windows is restored from the container and its hash matches the original.
