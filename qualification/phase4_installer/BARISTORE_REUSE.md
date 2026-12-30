# What Continuum Setup takes from BariStore, and what it adds

BariStore 1.7.5 (`068828d45fb95052b9afba6e83bc3da55b6a2e5e`, MIT; the pinned files are in `baristore.json`, notice in
`../NOTICE.md`). Continuum Setup uses BariStore's code for every request to Apple and the iPhone, and for signing. What it adds
is only what BariStore doesn't have: one agreement per change, a record written before each request, and checks afterwards.

| Step | BariStore's own code that does it | What Continuum adds, and why |
| --- | --- | --- |
| Sign-in | `apple.gsa.login`, `apple.anisette` | `apple.restrict`: two of SideStore's own anisette servers, no list from the web, no log; the sign-in page (`signin.py`) |
| Account calls | `apple.portal.Portal.call` (every endpoint) | `apple.Account.change`: each change once, and "not sent" only if no byte of it left |
| Certificate | `portal.load_or_create_key`, `build_csr`, `MACHINE_NAME`, `spki_matches`; `Portal.adopt` and `sign.p12.open_p12` for one exported elsewhere | Asked for only after its own agreement, once (`journal.once`), with the same machine id at every try. `Portal.certificate` isn't used: it asks by itself, with a new machine id each time. Nothing is ever revoked (`Portal.revoke` is refused by the tests). `Account.import_certificate` (no command yet): under Setup's lock and not while an installation is open; refused if anything has the key's name, also a damaged file or a link; Apple's chain, valid now, listed once; the key is published only after every check, by `files.publish`, which never writes over anything (`Portal.adopt` itself would) |
| Device | the `listDevices` and `addDevice` endpoints, as `Portal.ensure_device` uses them | Its own agreement, naming this iPhone's model, iOS build and the end of its number. If it wasn't agreed to and Apple doesn't know the iPhone, the attempt stops before the certificate is asked for; read before, asked once, read again after an unclear answer (`journal.once`). `ensure_device` itself asks by itself, so the tests refuse it |
| App IDs | the `addAppId` endpoint, `portal.clean_name`, `FREE_APP_IDS` | The account ledger (`ledger.py`): reserved before it is asked, at most what the account has room for. `Portal.add_app_id` asks by itself, so the tests refuse it |
| App group | `Portal.assign_groups`, the `listApplicationGroups` and `addApplicationGroup` endpoints | Continuum sends `assign_groups`'s two requests (`updateAppId`, `assignApplicationGroupToAppId`) itself, each asked once (`journal.once`), because Apple replaces an App ID's groups with those it is sent and what an App ID has can't be read for sure: only an App ID this attempt made, proven by Apple's own answer to its `addAppId` (read as `Portal.add_app_id` reads it: `to_app_id`, same identifier, a portal id, kept in the journal at once, and matched with the listing), with no groups, is given one. Any other, also one that was missing when planned or found after a lost answer, stops before anything is sent. A group list with a name or id twice stops it. Groups are named "Continuum", not "BariStore …" (`Portal.group_ids`) |
| Profile | `Portal.profile`, `sign.bundle.profile_plist` | `package.fits`: the team, the certificate, this iPhone and the group, before signing |
| Signing | `sign.bundle.sign`, `Plan`, `Signing`, `codesign.Identity`, `sign.p12.pkcs12`, the Apple certificates in `certs/` | `verify.py` reads the signed package again and checks every signature without BariStore's code, on purpose: a second, independent reading |
| Sending, installing | `device.services.Afc`, `ServiceConn`, `STAGING`, `INSTALL`, `installed_profiles`, `install_profile` | Sending and installing are two steps instead of `services.install`'s one: the package is read back before the request to install, that request is written down right before it leaves, and Continuum's staged files are named apart from BariStore's `baristore-` ones. `services.install` is refused by the tests |
| The iPhone | `device.session.Session`, `pairing.*`, `device.services.app_container` | Only a pairing that proves it is this iPhone |

SideStore is in Continuum's package and renews it there (`ALTCertificate.p12`, `ALTCertificateID`). LiveContainer is the
app being installed. Neither can install Continuum the first time: this program does that.

Not designed yet, so still closed: repair (`REPAIR_IS_DESIGNED`), a proof of who signed an app on an iPhone
(`SIGNER_CAN_BE_PROVEN`), iOS versions tried without a computer (`QUALIFIED`), and `LIVE`.
