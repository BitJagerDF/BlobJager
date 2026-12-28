# BlobJager

Backs up the files of one Windows PC to Azure Blob Storage.

> **Files only.** BlobJager is not a system image. It does not back up Windows itself, programs, databases, Active Directory,
> permissions, file attributes or empty folders. It runs on Windows Server too, with the same limits: after a restore you set
> the permissions of a file share again yourself.
>
> **For one PC.** Every computer is set up by itself, and there is no overview of all your computers.

*Jager* is Dutch for hunter: BlobJager tracks down your files and brings them home to a blob container.

The first run of each month is a full backup; other runs upload only new and changed files. It has a small window, a
daily scheduled task and a restore function. It tests every month if your files can really be restored. There is nothing to install: it uses the Windows PowerShell 5.1 that is part
of Windows, and also runs on PowerShell 7.

## Start in 3 steps

**1. Prepare Azure.** Open [Azure Cloud Shell](https://shell.azure.com), choose Bash, paste this line and answer the questions:

    curl -fsSL https://raw.githubusercontent.com/BitJagerDF/BlobJager/main/azure-setup.sh | bash

It asks for the name of your computer, creates a private storage account that removes old backups by itself, and prints a URL.
Copy the URL.
([What it does](azure-setup.sh). Prefer to click? See [Prepare Azure by hand](#prepare-azure-by-hand).)

**2. Download BlobJager.** Get the zip from the [newest release](https://github.com/BitJagerDF/BlobJager/releases/latest),
unzip it and double-click `Start-BlobJager.cmd`.

**3. Paste the URL and click Start backing up.** That's all. It checks the connection, makes the first backup and repeats
it every day. By default it backs up `C:\Users`: everybody's files.

Do this too, it takes two minutes: click **Alarm...** so that you get [a message when backups stop](#alarm-when-backups-stop).

A second computer? Repeat the steps there, with its own name. Every computer gets its own container and its own URL, so
one computer can never see or change the backups of another.

Want to encrypt your backups with your own password? Read [Encryption](#encryption-optional) and turn it on before step 3.

## Good to know

The task runs daily as SYSTEM, also when nobody is signed in. If the computer was off at that time, it runs once it is
back on.

## Encryption (optional)

You decide. Both choices have a risk:

| | Off (default) | On |
|---|---|---|
| Who can read your files | Anybody who can read the container: people with access to the storage account, or with a leaked SAS URL | Only somebody with your password |
| What you need to restore | A SAS URL | A SAS URL **and the password** |
| Biggest risk | Somebody reads your files | **You lose the password, and with it every encrypted backup** |

> ### If you lose the password, your backups are lost
> Nobody can recover it: not BlobJager, not Microsoft. There is no reset and no back door.
>
> The computer remembers the key, so backups and restores there keep working without asking. That makes it easy to forget the
> password, until the computer is broken, stolen or reinstalled, which is exactly when you need it.
>
> - Save the password **before** you turn encryption on, somewhere that is **not on this computer**: a password manager, or
>   paper in a safe place. For a company, make sure a second person can reach it.
> - Test it: restore a file on another computer with the password.
> - After changing the password, keep the old one as long as backups made with it exist.

To turn it on or off, click **Encryption...** in the window, or run `-Action EnableEncryption` or `-Action DisableEncryption`
as administrator. To change the password, turn it off and on again. After each change the next backup is a new full backup.
Backups that are already in Azure stay as they are: older unencrypted ones remain readable until you remove them.

File contents, names and folders are encrypted on your computer before the upload, with AES-256 and a check that notices any
change. Still visible in Azure: the computer name, the dates of backups, and the number and rough size of files. The key comes
from your password, so use a long one. It needs .NET Framework 4.7.2 or newer, part of Windows since Windows 10 version 1803
and Windows Server 2019.

## When a backup is cut off

Restart, power cut, lost connection, closed window: the next run knows, and continues instead of starting over.

- A second task, `BlobJager resume`, looks every hour and 5 minutes after a restart. It continues an unfinished backup and
  does nothing if there is none.
- Files that were already uploaded are not uploaded again. A large file continues with its missing blocks, as long as the
  file did not change. Azure keeps loose blocks for a week.
- Short network problems are retried for a few minutes within the same run.
- A backup appears in the restore list only when it is complete.
- If the local list of files is lost or damaged, BlobJager takes the newest one from Azure.

## Difficult files

- **Size:** large files are sent in blocks, never loaded whole. Expect about 500 MB of memory during a backup.
- **Names:** long paths, emoji, any script, `#`, `%`, brackets, and names that start or end with a space or dot all work.
  Azure cannot hold every Windows path as a name: over 1024 characters, very deep, or with a part that ends in a dot or
  space. Those files are stored in a `_renamed` folder under a code. Restore gives them their real name back.
- **Open files:** read from a shadow copy.
- **Same name apart from upper and lower case** (possible in WSL and some Git folders): only one is backed up. The log names
  the other, and the backup ends with a warning.

## What is skipped

The list is in the window and you can edit it. By default it skips AppData, registry files, folders and files starting
with a dot directly in a user folder (`.vscode`, `.ssh`, `.gitconfig`), temporary files, caches, Windows folders, and
developer folders such as `node_modules`.

To skip more, use the buttons next to the list and then **Save changes**:

- **Skip folder...** skips one folder and everything in it.
- **Skip file types...** skips types such as `iso` or `mp4`, everywhere or only in one of the paths you back up.

You can also type a line yourself:

| Line | Skips |
|---|---|
| `*.iso` | Everything that ends in `.iso` |
| `C:\Data\**\*.iso` | The same, but only in `C:\Data` and the folders below it |
| `C:\Data\Old` | That folder, or that file |
| `C:\Data\*\cache` | `cache` in every folder directly in `C:\Data` |
| `cache` | Every file or folder with that name |

A pattern also skips folders whose name matches. **Preview** shows what is left before you back up. What you skip is left out
from the next backup on; earlier backups still have it until they are cleaned up.

To keep something from a skipped folder, add it as its own path, for example:

    C:\Users\you\AppData\Roaming\Microsoft\Signatures
    C:\Users\you\.ssh

Not copied either: OneDrive files that are online-only, because reading them would download them. Use local drives only;
mapped network drives do not exist for SYSTEM.

## Restore

Click **Restore...**, list the backups, pick a date and a target folder. Each entry is the complete state of that day, so
you never combine full and daily backups yourself. Files go into the target folder and never overwrite the originals. Every
file is checked after the download. If a restore is cut off, run it again with the same target: finished files are skipped.

On a new computer: run the line of step 1 again with the name of the **old** computer. Start the tool, paste that URL, click
Restore and type the old computer name. For
an encrypted backup it asks for the password.

### The monthly restore test

After the first backup, and then every 30 days, BlobJager downloads 10 random files, checks them and compares them with the
originals on your PC, unless you changed those since. The window shows the last result. Files over 100 MB are not picked.
To test now, run `-Action TestRestore` as administrator.

If a file is wrong, you get a note on the desktop and the alarm goes off, until the file is right again. Look in the log first:

- **It cannot be downloaded, or its size or checksum is wrong:** the backup in Azure is damaged or was changed. Click **Full
  backup now** to upload everything again.
- **It is not the same, although its date and size are:** the same can be true. Or a program changes this file without
  changing its date, as some encrypted containers do, and then BlobJager cannot see that it has to be uploaded again.

The test is a sample, on your own PC. It does not show that you still know your URL and your encryption password. So restore a
few files on another computer once a year.

## Alarm when backups stop

A broken PC cannot tell you that its backups stopped. So BlobJager reports every good backup to a monitoring service, and that
service warns you when it hears nothing.

1. Make a free account at [healthchecks.io](https://healthchecks.io) and add a check. Set **Period** to 1 day and **Grace
   Time** to 3 days, so that a weekend with the PC off is no alarm.
2. Copy the ping URL, click **Alarm...** in BlobJager, paste it and click **Test and save**.

You get an email when there was no good backup for 4 days. A wrong restore test or a URL that Azure refuses is reported
right away. The service sees the time and your internet address, nothing about your files.

Any service that waits for a visit to a web address works. When something is wrong BlobJager visits the same address with
`/fail` behind it; a service that doesn't know that still notices the silence.

## The URL: expired, leaked or stolen

The URL opens only the backups of one computer, and it cannot delete them. To replace it, run the line of step 1 again with
the **same computer name**. The old URL stops working within half a minute.

- **Expires soon:** paste the new URL and click **Save changes**. Nothing is uploaded again.
- **Leaked:** the same. Whoever has the old URL is locked out.
- **Computer stolen:** make a new URL and keep it for the restore.

**Set up with version 1.0.0?** That URL opens the container `backup`, shared by all your computers, and it cannot be stopped on
its own. Run the line of step 1 for each computer and paste its new URL. The next backup is a new full backup. The old backups
stay readable with the old URL, until they are removed as planned. To stop the old URL, first replace the first access key:
storage account > **Access keys** > **Rotate key** for key1. That stops every URL of the account, so make the new ones after it.

## Storage tier: what does it cost?

The tier decides how Azure charges you. Restoring starts at once in every tier. **Not sure? Leave it on Default.**

| Tier | Storing | Uploading and restoring | You pay at least | Choose it when |
|---|---|---|---|---|
| Default | As your storage account is set, normally Hot | | | You are not sure |
| Hot | Highest | Lowest | No minimum | You keep backups less than a month |
| Cool | Lower | Higher | 30 days per file | You keep backups for months |
| Cold | Lowest | Highest | 90 days per file | You hope never to need them |

Azure also charges for every upload. With very many small files, Cool or Cold can cost more than it saves. A change of tier is
only for new uploads; files already in Azure stay where they are. Look up the prices for your region in the
[Azure price list](https://azure.microsoft.com/pricing/details/storage/blobs/).

## Updates

Click **Check for updates** in the window, or run `-Action Update` as administrator. BlobJager downloads the newest release
from GitHub, checks it against the SHA-256 checksum GitHub publishes, and replaces both the running copy and the scheduled
one. Your settings stay. The old script is kept next to the new one as `BlobJager.ps1.previous`.

It never contacts GitHub on its own and never updates by itself. The checksum catches a damaged download. It does not
protect you if somebody takes over the GitHub repository; the script is not signed.

## Prepare Azure by hand

Only if you don't use the line in step 1:

1. In your storage account, create a private container for each computer, for example `pc-anna-laptop`.
2. So that you can stop the URL later: open the container > **Access policy** > add a **stored access policy** with the
   permissions **Read, Create, Write, List**. Leave **Delete** off, so the URL cannot delete your backups.
3. Next to the container, click **...** > **Generate SAS**. Set the signing method to **Account key** (a user delegation
   key stops working after 7 days at most). Choose your policy, set an expiry date and allow HTTPS only.
4. Click **Generate SAS token and URL** and copy the **Blob SAS URL** (not just the token).
5. Storage account > **Data protection**: turn on **soft delete for blobs**. The token can still overwrite files; this lets
   you undo that.
6. Set up the removal of old backups, below.

## Removing old backups

BlobJager never deletes anything in Azure. The line in step 1 lets Azure do it. By hand: storage account > **Lifecycle management** > add a rule that
deletes blobs in this container some days after they were last modified. Daily backups depend on that month's full backup,
so add 31 days to what you want to keep: use 121 to be able to go back 90 days.

## If something goes wrong

- If the token is refused, a restore test fails or no backup has worked for 3 days, a note called `BACKUP PROBLEM - read me.txt` appears on the
  desktop. It also appears after a backup when the token expires within 14 days. See
  [The URL](#the-url-expired-leaked-or-stolen).
- Logs: `C:\ProgramData\BlobJager\logs`
- If Windows does not let it start, open PowerShell as administrator, go to the unzipped folder and run:

      Get-ChildItem -File | Unblock-File
      powershell -NoProfile -STA -ExecutionPolicy Bypass -File .\BlobJager.ps1

## Command line (run PowerShell as administrator)

    .\BlobJager.ps1 -Action Backup [-Mode Full]
    .\BlobJager.ps1 -Action Resume
    .\BlobJager.ps1 -Action Preview
    .\BlobJager.ps1 -Action ListRuns
    .\BlobJager.ps1 -Action Restore -RestoreTo D:\Restore -Filter '*\Documents\*'
    .\BlobJager.ps1 -Action TestRestore
    .\BlobJager.ps1 -Action Schedule
    .\BlobJager.ps1 -Action Unschedule
    .\BlobJager.ps1 -Action EnableEncryption
    .\BlobJager.ps1 -Action DisableEncryption
    .\BlobJager.ps1 -Action CheckUpdate
    .\BlobJager.ps1 -Action Update
    .\BlobJager.ps1 -Action Version

Paths and exclusions are plain text files in `C:\ProgramData\BlobJager` (`paths.txt`, `exclusions.txt`), so you can copy
them to another computer. The SAS URL and the encryption key are protected for this computer and have to be entered again on
another one.

## Development

`src` holds the tool, `tests` the Pester tests, `package.ps1` builds the zip. Run lint, tests and a smoke test before every
commit. The tools are downloaded to `.tools`; nothing is installed.

    ./build.ps1     # Windows, or anywhere with PowerShell
    ./verify.sh     # Linux, also without PowerShell

Every pull request runs the same checks on Linux and on Windows Server 2022 and 2025, with Windows PowerShell 5.1 and
PowerShell 7. On Windows it also makes and restores real backups, against the Azurite storage emulator.

To release: raise `$AppVersion` in `src/BlobJager.ps1` in a pull request, merge it, then tag that commit on `main`
(`git tag v1.2.3 && git push origin v1.2.3`). The release workflow checks everything again and publishes the zip.

## License

MIT, © BitJager. See the license file.

BlobJager is an independent project, not affiliated with or endorsed by Microsoft. Azure, Windows and PowerShell are
trademarks of Microsoft.
