# BlobJager

PowerShell backup for Windows Servers and Workstations to Azure Blob Storage.

*Jager* is Dutch for hunter: BlobJager tracks down your files and brings them home to a blob container.

> **Status: early development.** This is the module skeleton. It has no backup or restore commands yet, so don't rely
> on it to protect anything.

## Requirements

- Windows Server or Windows workstation
- Windows PowerShell 5.1 or PowerShell 7
- An Azure Storage Account with a blob container

## Try it

```powershell
git clone https://github.com/BitJagerDF/BlobJager.git
Import-Module ./BlobJager/src/BlobJager/BlobJager.psd1
```

## Development

| Path | Contents |
|---|---|
| `src/BlobJager/Public` | Commands for users, one function per file |
| `src/BlobJager/Private` | Internal helpers, one function per file |
| `tests` | Pester tests |

Run lint, tests and a smoke test before every commit. The tools are downloaded to `.tools`; nothing is installed.

```powershell
./build.ps1     # Windows, or anywhere with PowerShell
```

```bash
./verify.sh     # Linux, also without PowerShell
```

Every pull request runs the same checks on Linux and on Windows Server 2022 and 2025, with Windows PowerShell 5.1 and
PowerShell 7.

## License

[MIT](LICENSE) © BitJager

BlobJager is an independent project, not affiliated with or endorsed by Microsoft. Azure, Windows and PowerShell are
trademarks of Microsoft.
