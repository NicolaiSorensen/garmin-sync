"""Sign in to Garmin once, on your own PC, and write the seed `session.json`.

    pip install garminconnect==0.3.21
    python deploy/azure/capture_session.py

Asks for the email, the password (not echoed) and the MFA code if the account has one,
signs in through the `garminconnect` library as the Android app would, and writes
`session.json` in the current directory:

    {"refresh_token": "...", "client_id": "GARMIN_CONNECT_MOBILE_ANDROID_DI_2025Q2"}

which is exactly what `garmin-ingest` reads from `GARMIN_SESSION_FROM`
(crates/garmin/src/session.rs). The password is not stored anywhere.

The refresh token rolls on every use, so nothing else may use it after this: the
library's own token directory is deleted before this script ends, and `session.json` is
yours to delete once it is in Key Vault.
"""

import getpass
import json
import shutil
import sys
from pathlib import Path

TOKENS = Path("garmin-tokens")
OUT = Path("session.json")


def main() -> int:
    token_file = TOKENS / "garmin_tokens.json"
    if not token_file.exists():
        from garminconnect import Garmin

        Garmin(
            input("Garmin email: "),
            getpass.getpass("Garmin password: "),
            prompt_mfa=lambda: input("MFA code: "),
        ).login(str(TOKENS))
    try:
        tokens = json.loads(token_file.read_text(encoding="utf-8"))
        session = {
            "refresh_token": tokens["di_refresh_token"],
            "client_id": tokens["di_client_id"],
        }
        if not session["refresh_token"] or not session["client_id"]:
            raise KeyError("di_refresh_token")
    except (OSError, KeyError, ValueError) as error:
        print(f"no refresh token in {token_file}: {error!r}", file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(TOKENS, ignore_errors=True)
    OUT.write_text(json.dumps(session), encoding="utf-8")
    print(f"wrote {OUT} (client_id {session['client_id']}); the token itself is not shown")
    return 0


if __name__ == "__main__":
    sys.exit(main())
