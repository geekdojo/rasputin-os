#!/usr/bin/env python3
"""signin.py: the headless sign-in client for the OS smoke tests
(geekdojo/geekdojo-brain#967). One verb per run:

    signin.py create-account          --doors F --label L [--door home|app]
    signin.py enrol totp|passkey|passkey-2fa|recovery-codes   (same options)
    signin.py sign-in password|password-totp|password-passkey|passkey|recovery-code
    signin.py sign-out
    signin.py door-page
    signin.py reset-password passkey|recovery-code
    signin.py reset-password administrator --target T   (same options)
    signin.py set-password --new-password-file F [--then-sign-in]   (same options)
    signin.py device-join-leg --register-url URL   (same options)
    signin.py app-code-flow --client-id ID --redirect-uri URI   (same options)
    signin.py negative bad-origin|bad-rpid|no-up|no-uv|bad-signature|bad-challenge|
                       replay|admin-password-alone|no-app-access|
                       pkce-wrong-verifier|pkce-absent
    signin.py legacy-register --base URL --name N [--jar FILE]
    signin.py legacy-sign-in  --base URL --name N [--jar FILE]
    signin.py bridge          --base URL --name N --password-file F --email E

Every verb also takes --state DIR (0700, owned by the caller; files 0600)
and --ca FILE, and optionally --server-name, --connect ADDR:PORT,
--client-cert and --client-key, --timeout and --stock-theme. --doors names a
JSON file: {"home": {"origin", "realm", "client_id", "redirect_uri",
"post_logout_uri"}, "app": {...}}. No option takes a secret.

A door with a "console" object is signed in to through the console
(geekdojo/geekdojo-brain#993, signin_kit/console.py): {"origin":
"https://<cid>.local", "methods_route": "/api/me/sign-in-methods", "methods":
{"totp": "authenticator_app", "passkey": "passkey", "passkey-2fa":
"security_key", "recovery-codes": "recovery_codes"}}. Its redirect_uri is the
console's /api/auth/callback. Without one, the client is a public client of
stock Keycloak with its own PKCE and token exchange (the vectors' replay). A
console object that is not one, with an origin that is not https:// or a
route or method map that is missing, is Inconclusive.

Every Keycloak verb, legacy-register and legacy-sign-in also take --jar
FILE: once the verb passes, FILE is created 0600 (never over an existing file
or a link) as a Netscape cookie jar holding the console hosts' cookies only,
for curl -b. It cannot exist beforehand, and a jar that cannot be written is
Inconclusive. For the legacy verbs the console host is --base's, so the jar
carries the old console's session (geekdojo/geekdojo-brain#1018).

door-page makes one visit to the console's account creation and passes only
on the door's Rasputin-themed registration form (login-register). Every other
answer is Inconclusive (exit 2): the boot smoke polls it until the realm's
console client and registration are converged.

device-join-leg (geekdojo/geekdojo-brain#1035) is a person's device joining
the private network by signing in at the home door: --register-url is the
https:// registration URL the device printed. The coordinator sends the
browser to the door, the label's account signs in with its password, the
door returns to the coordinator's callback and the coordinator's
confirmation form is posted. It passes only on the coordinator's
registered page; any door page instead, the apps' no-access page among them,
fails as fact=sign-in admitted, naming what the page says.

app-code-flow (geekdojo/geekdojo-brain#1032) is an outside app's sign-in:
the code flow of the public PKCE client --client-id (an ext-<n> client) at
--door (an outside app's is --door app), returning to --redirect-uri, with the
label's password and any authenticator code it holds. The client is always
the public one, whatever the doors file says of the door, since the app
holds its own verifier. It passes once the code is exchanged for an ID token
naming the account. A return address the identity service does not hold for
the client is refused on the door's error page, and fails naming what that
page says.

The PASS line carries roles=<the account's console roles> after a console
sign-in and rp_id=<the page's RP ID> after a passkey's enrolment or sign-in.

set-password signs in with the current password the account's state file
holds (an administrator's temporary one), and at UPDATE_PASSWORD posts the
password read from --new-password-file: a regular file, mode 0600, not
empty, one trailing newline dropped. When the api's door answers with its
breached-password warning, it submits the page's own Keep form. With
--then-sign-in it then signs in with the new password. The new password is
never printed, logged or written down (the state file keeps the old one as
old_password); the stdout line names only its length.

bridge (geekdojo/geekdojo-brain#1005) runs the move's bridge after the
update with the passkey legacy-register made: begin, finish, then the
password step with the password read from --password-file (the same file
rules as --new-password-file) and --email. It passes when the api accepts
the old passkey and sets the first password and email; a refusal fails
naming the api's code, so a second run on an account that already has a
password fails naming has_password. On a pass the name and the password are
saved into the name's 0600 state file, as create-account saves its own, so
sign-in and enrol can use the moved account (geekdojo/geekdojo-brain#1012),
and the password joins the needles; a refusal writes nothing, and a state
file that cannot be saved is Inconclusive. The password and the email are
never printed or logged.

reset-password recovery-code (geekdojo/geekdojo-brain#992) starts at the
door's own "Forgot your password?" link, names the account, gives the
recovery code the page asks for, answers a privileged account's
authenticator code or passkey, and sets a new password. At the home door it
delivers the reset's return to the console, whose answer must be
?signin=reset-done; at the app door the door's own page must say the password
is changed. The new password is saved to the state file as soon as the door
leaves its update page, before the return is read, so a later failure never
leaves the state file holding a password the server no longer takes. It then
fails if the refresh token the account last held still refreshes (a session
remains) or if the old password still signs in, and signs in with the new
one.

reset-password administrator --label A --target T (geekdojo/geekdojo-brain#992)
is A's reset of T's password at a console door. A is an administrator whose
state holds a console session (a sign-in password-totp before it) and an
authenticator app; T's state holds its account id, which every console
sign-in records from /api/auth/me. It makes a temporary password, posts
POST /api/accounts/{id}/reset-password with A's session, follows the next it
returns to the fresh sign-in in the same jar and answers it with
password-totp, and reads the Job it submitted until the Job ends. Once the
Job exists, the temporary password is saved as T's password (the previous
one as old_password), so set-password can then sign T in and set its own
password at UPDATE_PASSWORD. It passes only when the Job succeeds, and the
line names the Job's id and end state. No password is printed or logged.

Stdout is exactly one line, `signin <verb> PASS|FAIL|INCONCLUSIVE <fact>`; a
failed fact's line starts `fact=<its name>: ` before its sentence.
Exit 0: the fact held. 1: a named fact failed. 2: the run could not tell
(an unknown or missing page id, an empty page, no HTTP answer, TLS failing
against --ca, openssl missing, a bad state directory, bad arguments). It
never passes on absence. stderr carries `level= event=` lines and no secret.

Run with python3 -I. Standard library and openssl only. This file is the
composition root; the modules are in signin_kit/.
"""

import argparse
import http.cookiejar
import json
import os
import shutil
import stat
import sys
import time
import urllib.parse

# python3 -I leaves the script's own directory off sys.path; signin_kit,
# beside this file, is added back, and nothing else.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from signin_kit import console, flows, legacy, passkey  # noqa: E402
from signin_kit.errors import EXIT_FACT_FAILED, EXIT_PASS, FactFailed, Inconclusive, SigninError  # noqa: E402
from signin_kit.log import Log  # noqa: E402
from signin_kit.state import State  # noqa: E402
from signin_kit.transport import HttpsOpener, Transport, ssl_context  # noqa: E402

SOFT_PASSKEY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "soft-passkey.py")
WORDS = {EXIT_PASS: "PASS", EXIT_FACT_FAILED: "FAIL"}
LEGACY_VERBS = ("legacy-register", "legacy-sign-in", "bridge")
JAR_HELP = "once the verb passes, a new 0600 Netscape jar of the console's cookies"


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Inconclusive(f"Bad arguments: {message}.")


def build_parser():
    common = _Parser(add_help=False)
    common.add_argument("--state", required=True, help="the 0700 state directory")
    common.add_argument("--ca", required=True, help="the CA certificate the server must chain to")
    common.add_argument("--server-name", help="the SNI and certificate name (default: the URL's host)")
    common.add_argument("--connect", help="ADDR:PORT every connection goes to")
    common.add_argument("--client-cert", help="a client certificate to present, PEM")
    common.add_argument("--client-key", help="its key file")
    common.add_argument("--timeout", type=float, default=30, help="seconds per HTTP call")
    common.add_argument("--stock-theme", action="store_true",
                        help="accept pages without the Rasputin theme marker")
    common.add_argument("--soft-passkey", default=SOFT_PASSKEY, help=argparse.SUPPRESS)
    keycloak = _Parser(add_help=False, parents=[common])
    keycloak.add_argument("--doors", required=True, help="the doors' JSON file")
    keycloak.add_argument("--label", required=True, help="the account label")
    keycloak.add_argument("--door", choices=("home", "app"), default="home")
    keycloak.add_argument("--jar", help=JAR_HELP)
    old = _Parser(add_help=False, parents=[common])
    old.add_argument("--base", required=True, help="the console's https:// base URL")
    old.add_argument("--name", required=True, help="the operator's name")

    parser = _Parser(prog="signin.py", description="The headless sign-in client.")
    verbs = parser.add_subparsers(dest="verb", required=True, parser_class=_Parser)
    verbs.add_parser("create-account", parents=[keycloak])
    verbs.add_parser("enrol", parents=[keycloak]).add_argument("what", choices=sorted(flows.ENROL_ACTIONS))
    verbs.add_parser("sign-in", parents=[keycloak]).add_argument("what", choices=flows.SIGN_IN_METHODS)
    verbs.add_parser("sign-out", parents=[keycloak])
    verbs.add_parser("door-page", parents=[keycloak])
    reset = verbs.add_parser("reset-password", parents=[keycloak])
    reset.add_argument("what", choices=flows.RESET_METHODS)
    reset.add_argument("--target", help="administrator only: the label of the account reset")
    setpw = verbs.add_parser("set-password", parents=[keycloak])
    setpw.add_argument("--new-password-file", required=True, help="a 0600 file holding the new password")
    setpw.add_argument("--then-sign-in", action="store_true", help="sign in with the new password after")
    verbs.add_parser("device-join-leg", parents=[keycloak]).add_argument(
        "--register-url", required=True, help="the https:// registration URL the device printed")
    code_flow = verbs.add_parser("app-code-flow", parents=[keycloak])
    code_flow.add_argument("--client-id", required=True, help="the outside app's public client id")
    code_flow.add_argument("--redirect-uri", required=True, help="the return address the flow asks for")
    verbs.add_parser("negative", parents=[keycloak]).add_argument("what", choices=sorted(flows.NEGATIVES))
    for verb in ("legacy-register", "legacy-sign-in"):
        verbs.add_parser(verb, parents=[old]).add_argument("--jar", help=JAR_HELP)
    bridge = verbs.add_parser("bridge", parents=[old])
    bridge.set_defaults(jar=None)
    bridge.add_argument("--password-file", required=True, help="a 0600 file holding the first password")
    bridge.add_argument("--email", required=True, help="the account's email address")
    return parser


def _console_block(path, name, block):
    """A door's console object, checked: (origin, route, method map)."""
    if not isinstance(block, dict):
        raise Inconclusive(f"The doors file {path} gives door {name} a console that is not an object.")
    origin, route, methods = block.get("origin"), block.get("methods_route"), block.get("methods")
    if not isinstance(origin, str) or not origin.startswith("https://") or not urllib.parse.urlsplit(origin).hostname:
        raise Inconclusive(f"The doors file {path} gives door {name} a console origin that is not https://<host>.")
    if not isinstance(route, str) or not route.startswith("/"):
        raise Inconclusive(f"The doors file {path} gives door {name}'s console no methods_route.")
    if not isinstance(methods, dict) or set(methods) != set(flows.ENROL_ACTIONS) \
            or not all(isinstance(v, str) and v for v in methods.values()):
        raise Inconclusive(f"The doors file {path} gives door {name}'s console no method for each of "
                           f"{', '.join(sorted(flows.ENROL_ACTIONS))}.")
    return origin.rstrip("/"), route, methods


def load_doors(path, transport_for, state, rng):
    """The doors, each with the client strategy that signs in there, and the
    one transport they share. transport_for(hosts, stops) builds it: the
    door hosts and each console's host, and the console paths never
    followed."""
    try:
        with open(path, encoding="utf-8") as f:
            raw = json.load(f)
        doors = {name: flows.Door(name, d["origin"], d["realm"], d["client_id"], d["redirect_uri"],
                                  d.get("post_logout_uri", "")) for name, d in raw.items()}
        consoles = {name: _console_block(path, name, d["console"]) for name, d in raw.items() if "console" in d}
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as err:
        raise Inconclusive(f"The doors file {path} could not be read ({type(err).__name__}).") from err
    hosts = {d.host for d in doors.values()} | {urllib.parse.urlsplit(c[0]).hostname for c in consoles.values()}
    stops = set().union(*(console.ConsoleClient.stops(c[0]) for c in consoles.values()))
    transport = transport_for(hosts, stops)
    for name, door in doors.items():
        door.client = (console.ConsoleClient(transport, state, *consoles[name]) if name in consoles
                       else console.PublicClient(transport, state, rng))
    return doors, transport


def check_jar_absent(path):
    if path and os.path.lexists(path):
        raise Inconclusive(f"The jar {path} already exists, and the client never writes over a file.")


def write_jar(path, cookies):
    """A new 0600 Netscape cookie jar at path holding cookies, never over an
    existing file or through a link. The sentence never holds a value."""
    check_jar_absent(path)
    lines = ["# Netscape HTTP Cookie File"]
    for c in cookies:
        domain = ("#HttpOnly_" if c.has_nonstandard_attr("HttpOnly") else "") + c.domain
        lines.append("\t".join([domain, "TRUE" if c.domain.startswith(".") else "FALSE", c.path,
                                "TRUE" if c.secure else "FALSE", str(c.expires or 0), c.name, c.value or ""]))
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
    except OSError as err:
        raise Inconclusive(f"The jar {path} could not be written ({type(err).__name__}).") from err


def read_password_file(path):
    """The password in a regular 0600 file, less one trailing newline. Any
    other mode, an empty file or an unreadable one is Inconclusive, and the
    sentence never carries the file's content."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError as err:
        raise Inconclusive(f"The password file {path} could not be opened ({type(err).__name__}).") from err
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise Inconclusive(f"The password file {path} is not a regular file.")
        if stat.S_IMODE(info.st_mode) != 0o600:
            raise Inconclusive(f"The password file {path} is mode {stat.S_IMODE(info.st_mode):04o}, not 0600.")
        raw = f.read()
    try:
        password = raw.decode("utf-8")
    except UnicodeDecodeError as err:
        raise Inconclusive(f"The password file {path} is not UTF-8.") from err
    password = password.removesuffix("\n")
    if not password:
        raise Inconclusive(f"The password file {path} is empty.")
    return password


def connect_address(value):
    if not value:
        return None
    host, sep, port = value.rpartition(":")
    if not sep or not host or not port.isdigit():
        raise Inconclusive(f"Bad arguments: --connect {value} is not ADDR:PORT.")
    return host, int(port)


def https_opener(args):
    """The production opener factory."""
    return HttpsOpener(ssl_context(args.ca, args.client_cert, args.client_key),
                       connect_address(args.connect), args.server_name, args.timeout)


def run_verb(args, clock, rng, passkeys, opener_factory, state, log, trace, held_secrets):
    soft = passkey.load_soft_passkey(args.soft_passkey)
    jar = http.cookiejar.CookieJar()
    if args.verb in LEGACY_VERBS:
        base = args.base.rstrip("/")
        host = urllib.parse.urlsplit(base).hostname
        if args.verb == "bridge":
            # Held in memory for the log's redaction; bridge saves the
            # password into the state file, and so the needles, on a pass.
            password = read_password_file(args.password_file)
            held_secrets.update((password, args.email))
        check_jar_absent(args.jar)
        transport = Transport(opener_factory(args), {host}, jar, state, log)
        old = legacy.Legacy(transport, state, soft, passkeys, rng, jar)
        if args.verb == "bridge":
            return old.bridge(base, args.name, password, args.email)
        fact = old.register(base, args.name) if args.verb == "legacy-register" else old.sign_in(base, args.name)
        if args.jar:
            write_jar(args.jar, transport.cookies(host))
        return fact
    if args.verb == "reset-password" and (args.what == "administrator") != bool(args.target):
        raise Inconclusive("Bad arguments: --target is given with reset-password administrator, and only there.")
    if args.verb == "set-password":
        # Held in memory for the log's redaction, never in the needles file.
        new_password = read_password_file(args.new_password_file)
        held_secrets.add(new_password)
    check_jar_absent(args.jar)
    extra_hosts = set()
    if args.verb == "device-join-leg":
        split = urllib.parse.urlsplit(args.register_url)
        if split.scheme != "https" or not split.hostname:
            raise Inconclusive("Bad arguments: --register-url is not an https:// URL.")
        extra_hosts.add(split.hostname)
    if args.verb == "app-code-flow" and not urllib.parse.urlsplit(args.redirect_uri).scheme:
        raise Inconclusive("Bad arguments: --redirect-uri is not an absolute address.")
    doors, transport = load_doors(args.doors, lambda hosts, stops: Transport(
        opener_factory(args), set(hosts) | extra_hosts, jar, state, log, stops), state, rng)
    verbs = flows.Flows(transport, doors, state, soft, passkeys, clock, rng, log)
    detail = ""
    if args.verb == "door-page":
        detail = f"{verbs.door_page(trace, args.door)}; "
    elif args.verb == "create-account":
        verbs.create_account(trace, args.label, args.door)
    elif args.verb == "enrol":
        verbs.enrol(trace, args.what, args.label, args.door)
    elif args.verb == "sign-in":
        verbs.sign_in(trace, args.what, args.label, args.door)
    elif args.verb == "sign-out":
        verbs.sign_out(trace, args.label, args.door)
    elif args.verb == "reset-password" and args.what == "administrator":
        detail = f"{verbs.reset_password_administrator(trace, args.label, args.target, args.door)}; "
    elif args.verb == "reset-password" and args.what == "recovery-code":
        detail = f"{verbs.reset_password_recovery_code(trace, args.label, args.door)}; "
    elif args.verb == "reset-password":
        verbs.reset_password_passkey(trace, args.label, args.door)
    elif args.verb == "set-password":
        detail = f"{verbs.set_password(trace, args.label, args.door, new_password, args.then_sign_in)}; "
    elif args.verb == "device-join-leg":
        detail = f"{verbs.device_join_leg(trace, args.label, args.register_url)}; "
    elif args.verb == "app-code-flow":
        outside = console.PublicClient(transport, state, rng)
        detail = f"{verbs.app_code_flow(trace, args.label, args.door, args.client_id, args.redirect_uri, outside)}; "
    else:
        detail = f"refused: {verbs.negative(trace, args.what, args.label, args.door)}; "
    if args.jar:
        hosts = {d.client.host for d in doors.values() if d.client.launches}
        write_jar(args.jar, [c for h in sorted(hosts) for c in transport.cookies(h)])
    notes = "".join(f"{k}={v}; " for k, v in trace.notes.items())
    return f"{detail}{notes}pages={','.join(trace.page_ids) or '-'}"


def main(argv, env, stdout, stderr, clock, rng, signer_factory, opener_factory):
    """Run one verb; print its one stdout line; return its exit code."""
    verb = argv[0] if argv and not argv[0].startswith("-") else "-"
    held = {}
    held_secrets = set()
    log = Log(stderr, lambda: (held["state"].needles() if "state" in held else set()) | held_secrets)
    trace = None
    try:
        args = build_parser().parse_args(argv)
        trace = flows.Trace(args.stock_theme)
        if shutil.which("openssl", path=env.get("PATH", "")) is None:
            raise Inconclusive("openssl is not on PATH, so the client cannot make or use a passkey.")
        held["state"] = State(args.state, os.getuid())
        log.info("start", verb=verb)
        fact = run_verb(args, clock, rng, signer_factory(), opener_factory, held["state"], log, trace,
                       held_secrets)
        code = EXIT_PASS
    except SigninError as err:
        code, fact = err.exit_code, err.sentence
        if isinstance(err, FactFailed) and err.fields.get("fact"):
            # The fact's name leads, so a wrapper can name it without parsing the sentence.
            fact = f"fact={err.fields['fact']}: {err.sentence}"
    except Exception as err:  # noqa: BLE001 - an unforeseen error is never a pass or a failed fact
        code, fact = 2, f"The client stopped on an unexpected {type(err).__name__}."
    pages_seen = ",".join(trace.page_ids) if trace else ""
    log.emit("info" if code == EXIT_PASS else "error", "end", verb=verb, exit=code, pages=pages_seen or "-")
    stdout.write(f"signin {verb} {WORDS.get(code, 'INCONCLUSIVE')} {fact}\n")
    stdout.flush()
    return code


class Clock:
    def now(self):
        return time.time()

    def sleep_until(self, when):
        delay = when - time.time()
        if delay > 0:
            time.sleep(delay)


if __name__ == "__main__":
    os.umask(0o077)
    sys.exit(main(sys.argv[1:], os.environ, sys.stdout, sys.stderr, Clock(), os.urandom,
                  passkey.OpensslPasskeys, https_opener))
