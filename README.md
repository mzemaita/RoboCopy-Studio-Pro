<div align="center">

# RoboCopy Studio Pro

**A portable, professional interface for Microsoft Robocopy.**

Build, validate, simulate, run and schedule file-copy jobs from one clear screen,<br>
with no installer and no command-line syntax to memorise.

![Version](https://img.shields.io/badge/version-1.4.7-0F6CBD)
![Platform](https://img.shields.io/badge/platform-Windows-0F6CBD)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207-0F6CBD)
![Install](https://img.shields.io/badge/install-none%20(portable)-2E7D32)

<img src="screenshots/hero.png" alt="RoboCopy Studio Pro job list and job editor" width="100%">

</div>

## Overview

Robocopy is the standard tool for copying, synchronising and migrating files on Windows. It is fast and dependable, but its many switches make it easy to get a job wrong, and a misdirected mirror can delete data.

RoboCopy Studio Pro presents every Robocopy option with a clear name, checks each job as you build it, shows the exact command it will run, and requires a reviewed dry run before any job deletes files. It is a single PowerShell file that runs without installation.

## Features

| Capability | Description |
| --- | --- |
| **Complete job editor** | Copy mode, comparison, NTFS permissions, threads, filters, logging, retries and throttling on one screen, with the Robocopy switch shown for each option. |
| **Live validation** | Detects conflicting or risky settings as you work, offers one-click fixes, and displays the exact `robocopy` command. |
| **Preview (dry run)** | Preview any job to see, in plain words, what Start would do: new files, updates, conflicts, deletes and files already the same. Nothing changes. |
| **Protected deletes** | Mirror and Move jobs show the delete list before they first delete anything. Approve it once and Start runs straight through after that; it asks again if the job's folders or options change or a run would delete far more. |
| **Concurrent jobs** | Run several jobs at once with pause, resume and stop. Progress shows the percentage, files and data copied of the total, live speed, and time left. |
| **Scheduling and alerts** | Schedule jobs with Windows Task Scheduler as your own account, a service account or Local System, watch scheduled runs live from the app, and send email notifications through your SMTP server. |
| **Network credentials** | Save accounts for `\\server\share` paths; passwords are encrypted by Windows (DPAPI). |
| **Run history** | Every run is recorded with its result, file counts and a plain-language explanation of the exit code. |
| **Portable jobs** | Export jobs and import them on another computer. |
| **Built-in updates** | Tells you when a newer version is on GitHub, shows what changed, then downloads, checks, installs and reopens it. |

<table>
<tr>
<td width="50%"><img src="screenshots/preview.png" alt="Preview result listing what Start would copy, update and delete"></td>
<td width="50%"><img src="screenshots/mirror-review.png" alt="Review window shown before a Mirror job deletes files"></td>
</tr>
<tr>
<td align="center"><sub>Preview says in plain words what Start will do</sub></td>
<td align="center"><sub>Delete review, approved once per job</sub></td>
</tr>
<tr>
<td colspan="2"><img src="screenshots/progress.png" alt="Live progress window for a running job"></td>
</tr>
<tr>
<td colspan="2" align="center"><sub>Live progress with percentage, speed and time left</sub></td>
</tr>
</table>

## Getting started

**Easiest: the portable exe.** Download `RoboCopyStudioPro.exe` from the [latest release](../../releases/latest), put it in its own folder, and double-click it. It asks for administrator rights when it opens (so schedules can always be saved; you can turn this off in Settings), and keeps its data in a `RoboCopyStudioPro-Data` folder beside it. The exe isn't code-signed yet, so Windows SmartScreen may show *Windows protected your PC*: click **More info**, then **Run anyway**.

**Or run the script:**

1. Download [`RoboCopyStudioPro.ps1`](RoboCopyStudioPro.ps1) and save it to its own folder, for example `C:\Tools\RoboCopyStudioPro`.
2. If Windows reports that the script is not digitally signed, right-click it, choose **Properties**, select **Unblock**, and click **OK**.
3. Right-click `RoboCopyStudioPro.ps1` and choose **Run with PowerShell**.
4. Click **New job**, select a source and destination, click **Preview** to see what will happen, then click **Save and run**.

The application stores its jobs, settings and history in a `RoboCopyStudioPro-Data` folder created beside the script on first run. Nothing is installed and the registry is not modified.

## Updating

From version 1.4.7 the app checks GitHub for a newer version when it opens.

1. **Update available** appears at the top right.
2. Click it to read what changed. Choose **Download and install**, **Later** or **Skip this version**.
3. The app downloads the same kind of file you are running (`.exe` or `.ps1`), checks it against the SHA-256 GitHub lists and replaces your copy.
4. The old window closes and the new version opens. Jobs, settings and history are kept.

<table>
<tr>
<td width="50%"><img src="screenshots/update-available.png" alt="Update available button at the top of the main window"></td>
<td width="50%"><img src="screenshots/update-window.png" alt="Update window with release notes and Download and install"></td>
</tr>
<tr>
<td align="center"><sub>The app tells you</sub></td>
<td align="center"><sub>Read what's new, then install (example version shown)</sub></td>
</tr>
</table>

The old file is kept as `.old` until the new version has started. If a new version ever fails to start, rename that file back. To check by hand, use **About > Check for updates**; to turn the start-up check off, use **Settings > General**. The check reads only the public release list and sends nothing about you or your jobs.

Version 1.4.6 and earlier have no update check: install 1.4.7 once by hand.

## Requirements

| Component | Requirement |
| --- | --- |
| Operating system | Windows 10, Windows 11, or Windows Server 2016 and later |
| PowerShell | Windows PowerShell 5.1 (included with Windows) or PowerShell 7 |
| Robocopy | Included with Windows |
| Permissions | Starts as administrator by default (Windows asks); standard user works except for some scheduled jobs and open-file (VSS) copies |

## Documentation

The **[RoboCopy Studio Pro User Guide (PDF)](RoboCopy-Studio-Pro-User-Guide.pdf)** covers installation, a step-by-step first job, every screen and setting, scheduling, email alerts, and troubleshooting.

## Versioning

The current release is **1.4.7** (December 27, 2026). The version appears in the window title and the About window, and each entry in the run history records the version that performed it. Release notes are published on the [Releases](../../releases) page.

To upgrade by hand, replace `RoboCopyStudioPro.exe` or `RoboCopyStudioPro.ps1` with the new version in the same folder. Existing jobs, settings and history are kept.

## Important

Robocopy does not keep backups and cannot undo deletions. Always simulate a job first, maintain verified backups, and test Mirror and Move jobs on non-production data before using them in production.

## License

Released under the [MIT License](LICENSE).
