"""continuum install | update | repair [--full] | continue | check | cancel | forget | pair [FILE]   [--anisette=NAME]"""

import argparse
import os
import sys

from baristore import ashell

from . import Stop, check_live, prompt


def folder():
    base = os.path.expanduser("~")
    documents = os.path.join(base, "Documents")
    # In a-Shell only Documents can be written.
    return os.path.join(documents if ashell.is_ashell() and os.path.isdir(documents) else base, ".continuum-setup")


def options(arguments):
    p = argparse.ArgumentParser(prog="continuum", description="Installs or repairs Continuum.")
    p.add_argument("command", choices=("install", "update", "repair", "continue", "check", "cancel", "forget", "pair", "release"))
    p.add_argument("file", nargs="?", help="a pairing file, for: continuum pair; an update's id, for: continuum release")
    p.add_argument("--full", action="store_true", help="install again over the copy that is there")
    p.add_argument("--copy", help="which copy to repair, if there are more")
    p.add_argument("--release", default=".", help="the folder with keys.json, release.json and Continuum.ipa")
    p.add_argument("--previous", help="for update: the folder of the installed version, with its release.json and Continuum.ipa")
    p.add_argument("--anisette", help="the anisette server for this sign-in, by name: one or two of apple.SERVERS, or private alone")
    return p.parse_args(arguments)


def say(text):
    print(text, flush=True)


def yes(question):
    return input(question + " Type yes: ").strip().lower() == "yes"


def status(text, percent=None):
    print("\r%s%s   " % (text, "" if percent is None else " %d%%" % percent), end="" if percent is not None and percent < 100 else "\n", flush=True)


def ask_code(message, ways):
    say(message)
    for n, (_, label) in enumerate(ways, 1):
        say("  %d  %s" % (n, label))
    typed = input("The code, or a number from the list: ").strip()
    return ways[int(typed) - 1][0] if len(typed) < 6 and typed.isdigit() and 1 <= int(typed) <= len(ways) else typed


def choose_team(teams):
    for n, t in enumerate(teams, 1):
        say("  %d  %s" % (n, t.name))
    typed = input("Which team? ").strip()
    if not typed.isdigit() or not 1 <= int(typed) <= len(teams):
        raise Stop("Nothing was changed.")
    return teams[int(typed) - 1]


READING_TOO_LONG = ("Reading was stopped after %d minutes. It only reads: nothing was changed on your account or iPhone. Don't run it "
                    "again for now. Send this message, and wait." % (prompt.READING // 60))
CHANGING_TOO_LONG = ("This takes longer than usual. Keep a-Shell in front and wait: every request ends by itself. If you have to stop, "
                     "run continuum continue later: it checks with Apple and the iPhone before anything is asked again.")


def sign_in(signer=None, choose=None, purpose=None):
    """Signing in on a page in a-Shell's web view (signin.py): the account, or (account, team) with `choose(account, pick)`.
    `signer`: apple.sign_in."""
    if signer is None:
        from .apple import sign_in as signer
    from . import apple, signin
    apple.record = apple.Attempts()
    limit = signin.AuthLimit(folder())
    try:
        lines, ready = apple.prepare_sign_in(status)
        for line in lines:
            say(line)
        if not ready:
            raise Stop("Authentication data isn't ready. No Apple ID or password was requested.")
        limit.begin(yes)
        page = signin.SignIn(signer, choose, say=say, purpose=purpose or signin.PURPOSE)
        try:
            result = page.run()
        except Stop:
            for line in apple.record.lines():   # Here only, not on the page: the terminal's line to send.
                say(line)
            advice = limit.finish(page, apple.record)
            if advice:
                say(advice)
            raise
        limit.finish(page, apple.record, success=True)
        return result if choose is not None else result[0]
    finally:
        apple.prepared = None
        limit.close()


def reading(what, f, *a, watch=()):
    """`f(*a, status)` that only reads: signs of life, and stopped at its next step past the limit. `watch`: (object, names), whose
    calls keep the limit too."""
    with prompt.Waiting(status, what, prompt.READING, True, READING_TOO_LONG) as w:
        for thing, *names in watch:
            w.watch(thing, *names)
        return f(*a, w.status)


def changing(what, f, *a):
    """`f(*a, status)` that may change something: signs of life, advice at the limit, never stopped."""
    with prompt.Waiting(status, what, prompt.CHANGING, False, CHANGING_TOO_LONG) as w:
        return f(*a, w.status)


def read(path):
    from . import files
    data = files.read(path)
    if data is None:
        raise Stop("%s is missing. Download Continuum again." % os.path.basename(path))
    return data


def main(arguments=None):
    o = options(arguments)
    check_live()
    if o.anisette is not None:
        from . import apple
        apple.choose_servers(o.anisette)        # Stops, before anything, for a name that isn't one.
    os.umask(0o077)
    home = folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    from baristore import crypto, state
    from . import journal, link, setup
    local = ashell.is_ashell()
    if o.command == "pair":
        link.pair_with_file(read(o.file)) if o.file else link.pair(say, ashell.ios_version())
        return say("Paired. Next: continuum install")
    s = setup.Setup(home, crypto.ed25519_valid, status)
    phone = None
    try:
        if o.command == "cancel":
            waiting = s.journal.attempt
            if waiting is not None and waiting.get("kind") == setup.UPDATE and waiting["phase"] == journal.REVIEW:
                if not yes("This update isn't confirmed. A late install by iOS can't be ruled out, and what is in Continuum wasn't "
                           "checked. End it anyway, and let other things start again?"):
                    raise Stop("Nothing was changed.")
                ident = s.end_review()
                return say("Kept as an unresolved update, %s: it may still land. Nothing was deleted. Don't remove Continuum. Nothing "
                           "else starts until it is reviewed and released: continuum release %s" % (ident, ident))
            left = s.cancel()
            for name in left:
                say("If it is still there, delete this file in Files, in Continuum's folder: " + name)
            return say("Ended. Continuum is on the iPhone, but wasn't confirmed." if left else "Cancelled. Nothing was installed.")
        if o.command == "release":
            if not o.file or o.file not in s.journal.unresolved():
                raise Stop("Name one of the unresolved updates: " + (", ".join(s.journal.unresolved()) or "there are none."))
            typed = input("The update %s was never confirmed, and may still land later. Type its id again to let other things start: "
                          % o.file).strip()
            if typed != o.file:
                raise Stop("Nothing was changed.")
            s.release_incident(o.file)
            return say("Released. It stays on record.")
        if o.command == "forget":
            s.check_nothing_waits()
            if not yes("The signing key and the pairing will be deleted here. A full repair then needs a new certificate, and pairing again. Go on?"):
                raise Stop("Nothing was changed.")
            state.remove_tree(os.environ["BARISTORE_HOME"])
            if os.path.exists(os.environ["BARISTORE_HOME"]):
                raise Stop("Not everything could be deleted. Try again.")
            return say("Deleted.")
        if o.command == "check":
            found, still = s.check_again(sign_in())
            for name in found:
                say("Apple has it: " + name)
            for name in still:
                say("Not confirmed yet: " + name)
            return say("Nothing was sent again." if found or still else "Nothing is waiting for Apple.")
        phone = changing("Connecting to the iPhone", link.here if local else link.on_wifi)
        account = team = None
        waiting = s.journal.attempt
        if waiting is None:
            s.tidy(phone)
        if o.command != "continue" or (waiting and not waiting["dispatched"] and waiting["phase"] != journal.PRESENT):
            account, team = sign_in(choose=lambda account, pick: account.team(pick))
        if o.command != "continue":
            kind = setup.INSTALL if o.command == "install" else setup.UPDATE if o.command == "update" else setup.REPAIR if o.full else setup.RENEW
            attempt, asked = s.plan(kind, setup.PHONE if local else setup.COMPUTER, read(os.path.join(o.release, "keys.json")),
                                    read(os.path.join(o.release, "release.json")), account, team, phone, o.copy)
            for _, text in asked:
                say("- " + text)
            s.begin(attempt, [code for code, _ in asked] if yes("Go on?") else [])
        with prompt.Waiting(status, "Working", prompt.CHANGING, False, CHANGING_TOO_LONG) as w:
            s.status = w.status
            try:
                file = s.run(account, team, phone, os.path.join(o.release, "Continuum.ipa"),
                             (os.path.join(o.previous, "release.json"), os.path.join(o.previous, "Continuum.ipa")) if o.previous else None)
            finally:
                s.status = status
        if s.journal.attempt is not None and s.journal.attempt["kind"] == setup.UPDATE:
            say("Open Continuum yourself now, and look at it. Answer only after that.")
            opens = yes("Did it open, and does it show the new version?")
            data = opens and yes("Are your apps, and what is in them, there as before?")
            s.confirmed(opens, data, phone)
            return say("The update is done: it opens, and you saw your apps and their data." if opens and data else
                       "Noted. Nothing was deleted. Don't remove Continuum. Nothing else starts until this is looked at: "
                       "run continuum continue once it opens, or continuum cancel to end it as unconfirmed.")
        say("Open Continuum yourself now. In Settings, Pairing File, choose the file %s in its own folder. It is deleted afterwards. "
            "Answer only after that." % file)
        works = yes("Did Continuum open, and did it take the file?")
        for name in s.opened(works, phone):
            say("This file is not the one that was put there, so it was left alone: " + name)
        return say("Continuum opens. Whether it can renew itself shows only at its first renewal: start one in Renewal now, while it still works."
                   if works else "Nothing was deleted. Don't remove Continuum.")
    finally:
        if phone is not None:
            phone.close()
        s.close()


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. To go on: continuum continue")
    except Exception as e:
        # No details that could hold something private.
        sys.exit("Something went wrong (%s). Nothing is repeated by itself. To go on: continuum continue" % type(e).__name__)
