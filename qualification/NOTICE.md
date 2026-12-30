# Source notices

Experimental native qualification inputs, not a release or installable product.
The patch sets modify the pinned open-source projects listed in baseline.json:
[LiveContainer](https://github.com/LiveContainer/LiveContainer) and
[LiveContainer/SideStore](https://github.com/LiveContainer/SideStore).
Original copyright and license notices remain in those source trees.
The corresponding exact upstream revisions and dependency pins are specified
in baseline.json. Upstream AGPL-3.0 license text is included; the modifications
are supplied under the same license. Third-party dependencies retain their
respective licenses. Native compilation and device behavior are unverified.
No Apple account credentials, signing, packaging or release steps are supplied.

Continuum Setup (`phase4_installer`) uses files of BariStore 1.7.5, https://github.com/barismd/BariStore, commit
`068828d45fb95052b9afba6e83bc3da55b6a2e5e`, MIT License, Copyright (c) 2026 BariStore contributors. They are not in this repository. They are fetched
unchanged, and their license is put next to them.
The code here that signs in, signs and installs is switched off.
