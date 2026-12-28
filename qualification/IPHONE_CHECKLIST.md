# iPhone test checklist (not started)

Step by step version of [DEVICE_QUALIFICATION.md](DEVICE_QUALIFICATION.md), for
the person who holds the iPhone. That file decides if the two ever differ.
The update and recovery system (Phase 4) is not in this build and not part of this list.

## Do not start until every box is ticked

- [ ] The exact combined commit is approved by the coordinator: `________________`
- [ ] The full Mac run passed for that same commit: run `________________`
- [ ] The owner has allowed each signed installation by itself. One permission does not cover the others:
  - [ ] this version, for parts 1 to 5, 7 and 8
  - [ ] the older version, and this version over it, for part 6
  - [ ] a second LiveContainer, for part 9
- [ ] The iPhone is a spare one, or has a fresh backup and nothing on it that would be missed.
- [ ] The Apple ID is a test account.
- [ ] Three or four small test apps you may use, and one test tweak, are ready as files. No app has data you need.
- [ ] A helper with a computer can read the installed profile and its expiry date (steps marked **H**).

iPhone model `__________`  iOS `__________`  Installed with `__________`  Date `__________`

## Rules

- Go in order. The early parts are harmless, and part 8 interrupts things on purpose.
- Mark each step **OK**, **FAIL** or **SKIPPED** with a reason. Only OK if you saw it yourself.
- A screenshot helps. Hide your name, email address, device ID and certificate first. Never send pairing files, certificates or full logs.
- **Stop and report, do not retry**, if:
  - the Renewal tab keeps saying that something is pending and the steps here do not clear it;
  - the app says that a renewal worked but the date did not change;
  - an app or its data is gone;
  - the app does not open at all.
- Do not delete this app to fix something. That deletes the data inside it.

## 1. First start

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 1.1 | Do not open the app yet. In Safari, open a repository link, so that the link starts the app for the first time. | Repos asks about the repository. No sheet covers the question. | |
| 1.2 | Close the app fully and open it normally. | A **Welcome** sheet with steps. | |
| 1.3 | Look at the tabs. | **Apps, Repos, Renewal, Tweaks, Settings**, in this order. | |
| 1.4 | Close the sheet, close the app fully and open it again. | No second welcome sheet. | |
| 1.5 | In Settings, use one of the Import Certificate options at the top. Then open **Getting started**. | The certificate step is ticked. That means it was imported, not that signing works. | |
| 1.6 | In Renewal, tap **Manage signed apps**. | The signing manager opens. | |
| 1.7 | Come back and look at Renewal. | Each signed app has a date. The page says that the dates are what was recorded, not a check of the installed app. | |

## 2. Apps

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 2.1 | In Apps, tap **+** and install test app A from a file. Open it. | It opens. The remaining steps in **Getting started** are ticked. **Try opening it** is ticked even if an app fails to open. | |
| 2.2 | Change something in app A that it remembers. Close it and open it again. | The change is still there. | |
| 2.3 | Go back while app A is open. | App A has a badge in Apps. | |
| 2.4 | Try to uninstall app A while it is open. | Refused. The app and its data stay. | |
| 2.5 | Install app A again from its file while it is open, and choose to replace it. | Refused. Nothing changes. | |
| 2.6 | Touch and hold app A, and close it from the menu. | The badge goes away once it has ended. | |
| 2.7 | Now replace app A. | It works, and the change from 2.2 is still there. | |
| 2.8 | Replace app A again and force-close this app in the middle. Then open it again. | The version that was installed still opens. | |

## 3. Several apps at once

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 3.1 | Open apps A, B and C as windows. Write down how many stay open: `____` | Up to three. An iPhone with little memory may end one earlier. That is not a FAIL if the app shows it as closed. Renewal lists them under **Open apps**. | |
| 3.2 | If three are open, open app D. | Refused: three apps are already open. | |
| 3.3 | Open app A again. | It switches to app A. There is no second copy. | |
| 3.4 | Tap **Manage signed apps** in Renewal. | Refused until all apps are closed. | |
| 3.5 | Close app B in Renewal. Then open app D. | App B first shows as closing. App D opens only after that. | |
| 3.6 | Make an app crash, or have the helper end it. Then close its window. | The window goes away once, and its place becomes free. | |
| 3.7 | Use **Add to Home Screen** for app A, and open it from there with nothing else open. | App A opens. | |
| 3.8 | Use that Home Screen icon while other apps are open. | No app is ended without asking, and app A does not open twice. | |

## 4. Repos

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 4.1 | In Repos, add a repository address that starts with `https://`. | Its apps are listed. | |
| 4.2 | Add one that starts with `http://`. | Refused. | |
| 4.3 | Open a repository link in Safari. | Repos opens and asks before it adds anything. | |
| 4.4 | Install an app from Repos. | The usual install steps in Apps. If the repository has no checksum, a warning comes first. | |
| 4.5 | Turn on airplane mode and refresh. | An error you can understand. Saved repositories stay. | |
| 4.6 | Remove the repository. | It asks first. Installed apps stay. | |

## 5. Tweaks

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 5.1 | In Tweaks, make the folders `One` and `Two`, and import the test tweak into `One`. | It is listed. | |
| 5.2 | Set the tweak folder of app A to `One` and open app A. | App A opens with the tweak. | |
| 5.3 | Leave app A open. Try to rename and delete `One`, and to import into it. | Refused each time. App A goes on. | |
| 5.4 | Leave app A open. Import something at the top of Tweaks, for all apps. | Refused. | |
| 5.5 | Leave app A open. Import into `Two`. | It works. | |
| 5.6 | Sign `Two`, and at once open an app without tweaks. | The app opens. | |
| 5.7 | Leave app A open. **H:** if you can make a link in the app's folders, put one in `Two` to the tweak in `One`, and open an app that uses `Two`. | The app says that the tweak was not loaded, because links are not followed. | |
| 5.8 | Close app A and delete `One`. | It works. | |

## 6. Settings, and updating from an older version

Install the older test version first. In it, add a repository, change the tab order and hide one tab. Then install the new version over it.

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 6.1 | Open the new version. | Your apps and their data are there. No welcome sheet. | |
| 6.2 | Look at the tabs. | Your own order. Repos is where Sources was, and there is no Sources tab. | |
| 6.3 | Open Repos. | The repository from the older version is there. | |
| 6.4 | Compare Settings and **Advanced** with the older version. | Every option is there with the value you had. | |

## 7. Renewal without interruptions

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 7.1 | Close all apps. **H:** write down the installed expiry dates. | | |
| 7.2 | In the signing manager, pause renewals for one test app, then renew all. | The paused app is skipped. | |
| 7.3 | **H:** read the installed dates again. | Renewed apps have a later date that matches the app. The paused app has its old date. | |
| 7.4 | Look at the Renewal tab. | Dates, the paused app and the latest results match the signing manager. | |
| 7.5 | Renew this app itself. It may close. Open it again. | It opens and settles by itself. **H:** the installed date matches. | |
| 7.6 | Restart the iPhone and look at Renewal. | History and paused apps are still there. | |

## 8. Interruptions

**Only with the helper, and only if parts 1 to 7 are OK.** Write down the free storage first: `__________`

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 8.1 | Start an install in the signing manager and cut the connection **while it uploads**. | It fails and nothing is installed. | |
| 8.2 | Connect again and retry, **without a restart**. | It works. | |
| 8.3 | Do 8.1 and 8.2 for each way of connecting and for each kind of upload in DEVICE_QUALIFICATION.md. | The same each time. **H:** note the free storage after each one. | |
| 8.4 | Start a renewal and force-close the app before anything is sent. Open it again. | It recovers. Apps can be opened. | |
| 8.5 | Start an install and cut the connection **after the upload, while it installs**. | It does not say that it worked and does not repeat it. Apps stay blocked, and Renewal says that something is pending. | |
| 8.6 | While it is pending, try the share sheet, a `sidestore` link, a shortcut and the SideStore button. | All refused. | |
| 8.7 | While it is pending, open **Manage signed apps** in Renewal. | The signing manager opens, but refuses other changes to the device. | |
| 8.8 | If it is still pending, look at Renewal **before** any restart. | There is no **Clear pending status…** yet. | |
| 8.9 | Restart the iPhone once, open this app, and use **Clear pending status…**. | The app has noticed the restart. It can be cleared now, and only after it asks. | |
| 8.10 | **H:** compare the installed app and its date with what the app says. | They match, or the app says that it does not know. | |
| 8.11 | Force-close the app in the middle of a renewal. Then look at the history. | The renewal shows no result. It never shows success. | |

## 9. A second LiveContainer

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 9.1 | Install another LiveContainer and make app A a shared app. | Both show app A. | |
| 9.2 | Look for Repos in the second one, and open a repository link in it. | There is no Repos tab. It says to use the main one. | |
| 9.3 | Open app A in the first. Try to open, replace and uninstall it in the second. | Refused each time. | |
| 9.4 | While the first one installs over app A, open app A in the second. | Refused. It opens normally afterwards. | |
| 9.5 | While the first one signs app A, force-close it. Then change app A in the second. | It works. | |
| 9.6 | Open an app that uses the tweak folder `Two` in the first. Change `Two` in the second. | Refused. | |
| 9.7 | Start a renewal in the first, and at once open an app in the second. | Refused until the renewal has ended. | |

## 10. At the end

- [ ] Every step has a result, and every FAIL has a short description.
- [ ] **H:** the free storage is written down, and compared with part 8.
- [ ] The results go to the coordinator. A completed list is evidence for the review, not an approval.
