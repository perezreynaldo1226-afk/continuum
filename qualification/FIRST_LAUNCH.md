# What the first launch can show about an installation

An offline contract for a **first installation**. Nothing uses it. It does not open any gate, and it is not for repairs, renewals or anything that is
installed over an app that is there.

**Why:** the diagnostic on iOS 27.3.1 (24C101) showed no way to ask the iPhone which certificate signed an app and which code it is, and got no list of
extensions or permissions. So after a first installation Setup can't be certain. Continuum can look at itself once it is opened, and say what it finds.

**What it is worth:** it corroborates. It is **no proof of who signed the app, and no proof that it was installed as asked.** There is no result called
"proven". The coordinator decided that `corroborated` is only information for the user: it doesn't settle the attempt, allows no second try, and
opens neither a first installation nor a repair.

## Steps

| | Setup | On disk before |
| --- | --- | --- |
| 1 | `prepare`: makes a key for this one attempt. The public half and the attempt's number go into the app's `Info.plist`, which is then signed | the key |
| 2 | `bind`: writes down everything that is expected: the checked package's size and SHA-256, release, team, certificate, group, and for every part its name, cdhashes and permission | all of it, before the iPhone is asked to install. It never changes after that |
| 3 | The iPhone is asked to install, once, as today. Then it is restarted, and the user opens Continuum | as today |
| 4 | `challenge`: a signed question with 32 random bytes, open for 30 minutes, as a file in Continuum's Documents | the question |
| 5 | Continuum checks that its own Setup asked, for this attempt and this app, and writes what it finds in itself (`FirstLaunch.answer`). It doesn't get to know what is expected | |
| 6 | `accept`: first uses the question up, then looks at the iPhone and compares | that the question is used up, then the result |

## Who says it

| What | Said by | Can be checked without the app |
| --- | --- | --- |
| It is this iPhone, its iOS, and that it was restarted | iOS, through a connection that the pairing proves | Yes |
| An app with this name is there, with its storage, team and group | iOS | Yes |
| Its `Info.plist` has the marker of this very attempt | iOS | Yes, if iOS tells it. **Not tried on an iPhone.** The marker is not secret: who has the package can copy it into another one and sign that |
| Name of the signer | iOS | Yes, but every certificate of the same person has it |
| Release, certificate, code and permission of every part, and which extensions there are | **Only the app** | No |
| That the app opened | **Only the app.** The answer could also come from someone who can write into its Documents | No |

## Results

| Result | When | What Setup may do |
| --- | --- | --- |
| `unresolved` | Something is missing: no answer, a late, damaged or repeated one, no restart yet, iOS didn't tell something, iOS was updated, the permission ran out | Ask the app again. **Nothing else** |
| `contradicted` | Something is different: another release, team, certificate, code, permission, group or signer, or a part that is missing or too many | Nothing. It stays that way, also if a better answer comes later |
| `corroborated` | Everything fits | Tell the user what fits, and that it is not proof |

None of them installs again, deletes something, asks for an App ID, settles the attempt, or says that data was kept. That Continuum opened says nothing about data.
`SIGNER_CAN_BE_PROVEN` stays `False` for all three.

## What could go wrong

| Attack or fault | What happens |
| --- | --- |
| An old answer is sent again, or one for an earlier question | Not counted: each question is used once, and the answer has the hash of the exact question |
| Someone else asks Continuum | It answers only the key in its own signed `Info.plist` |
| Another app or person writes a file there that is no answer | Ignored. It neither uses the question up nor speaks against the app |
| Two copies of Setup use the same record | The second one can't open it: it has one owner, by the lock that Setup's other records have, from opening to closing. One that was closed can't do anything any more |
| A signed question has impossible times | Refused, also at the ends of the number range |
| Someone who can read and write Continuum's Documents (the user in Files, or a paired computer) makes up a perfect answer | **Not noticed.** That is why the result is never proof |
| They make up a wrong answer | `contradicted`. Nothing is lost, but it can't be cleared |
| The app was changed and signed by someone else | iOS shows another team or signer name, or there is no marker. If it was signed for the same person with another certificate, only the app's own word shows it, and a changed app can lie |
| Setup or the iPhone stops at any point | Everything that counts is on disk first. A question that was used up without a result is followed by a new one |
| Setup's folder is read by someone | They can ask this one copy what it is. The key is good for nothing else |
| Setup's folder is lost | The attempt can't be asked any more. It stays unresolved |

No secret is put into the app for this, and the files have names, dates and hashes only: no profile, no certificate, no Apple ID, no device number.

## Before it could be connected

1. This threat model and the evidence are reviewed.
2. A way for the user to see the result that can't be mistaken for "installed and checked".
3. The part that reads the running app: its own signature, cdhash, certificate and `embedded.mobileprovision`, and those of its extensions. It doesn't exist yet.
4. The marker needs one more entry (`firstLaunch`), and Setup and a tested iPhone the way for the two files.
5. That iOS tells the marker from `Info.plist` has to be seen on an iPhone.

**Not used, by decision:** the user's signing key, which Continuum has to renew itself. An answer signed with it would show who has the key, not that this
very build is running. The key of the question stays separate. Anything stronger needs its own threat model and review.
