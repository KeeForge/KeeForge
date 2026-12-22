"""The release tour's database: protected standard fields, an SSH key, a passkey and a login with a code."""

import base64
import subprocess
import tempfile
from pathlib import Path

from ._common import Generator, fixture_path, new_database, pykeepass, verify_keepassxc_lists_group

PASSWORD = "testpassword123"
OTP = "otpauth://totp/alpha:alpha-user?secret=JBSWY3DPEHPK3PXP&issuer=alpha&period=30&digits=6"
SSH_KEY_COMMENT = "keeforge-release-tour"


def protect(entry, *names: str) -> None:
    for name in names:
        entry._xpath(f'String/Key[text()="{name}"]/../Value', first=True).set("Protected", "True")


def generate_keys() -> tuple[bytes, str]:
    """A throwaway OpenSSH key and a throwaway P-256 key in PKCS #8 PEM."""
    with tempfile.TemporaryDirectory() as directory:
        ssh = Path(directory) / "id_ed25519"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", SSH_KEY_COMMENT, "-f", str(ssh)], check=True)
        passkey = subprocess.run(
            ["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-pkeyopt", "ec_param_enc:named_curve"],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        ).stdout
        return ssh.read_bytes(), passkey


def build(path: Path) -> None:
    kp = new_database(path, PASSWORD)
    ssh_key, passkey = generate_keys()

    protected = kp.add_group(kp.root_group, "Protected")
    hidden = kp.add_entry(protected, "Hidden Bits", "secret-user-v2", "hidden-pass-1",
                          url="https://hidden.example.com/login", notes="secret notes v2")
    protect(hidden, "UserName", "URL", "Notes")
    hidden.save_history()
    hidden.username = "secret-user-v3"
    hidden.notes = "secret notes v3"
    protect(hidden, "UserName", "URL", "Notes")
    kp.add_entry(protected, "Plain Bits", "plain-user", "plain-pass", url="https://plain.example.com", notes="plain notes")

    logins = kp.add_group(kp.root_group, "Logins")
    # Not in title order, so Database Order differs from it.
    for title, user in (("Zulu Login", "zulu-user"), ("Mike Login", "mike-user")):
        kp.add_entry(logins, title, user, "tour-weak", url=f"https://{title.split()[0].lower()}.example.com")
    alpha = kp.add_entry(logins, "Alpha Login", "alpha-user", "GroupTagAlpha1", url="https://alpha.example.com")
    alpha.otp = OTP

    ssh_group = kp.add_group(kp.root_group, "SSH")
    deploy = kp.add_entry(ssh_group, "Deploy Key", "git", "")
    deploy.add_attachment(kp.add_binary(ssh_key), "id_ed25519")

    passkeys = kp.add_group(kp.root_group, "Passkeys")
    site = kp.add_entry(passkeys, "Passkey Site", "pk-user", "", url="https://passkey.example.com")
    encoded = lambda value: base64.urlsafe_b64encode(value).decode().rstrip("=")
    site.set_custom_property("KPEX_PASSKEY_USERNAME", "pk-user")
    site.set_custom_property("KPEX_PASSKEY_RELYING_PARTY", "passkey.example.com")
    site.set_custom_property("KPEX_PASSKEY_CREDENTIAL_ID", encoded(b"release-tour-cred"), protect=True)
    site.set_custom_property("KPEX_PASSKEY_USER_HANDLE", encoded(b"release-tour-user"), protect=True)
    site.set_custom_property("KPEX_PASSKEY_PRIVATE_KEY_PEM", passkey, protect=True)
    kp.save()


def verify(path: Path, keepassxc_cli: str | None) -> None:
    kp = pykeepass.PyKeePass(str(path), password=PASSWORD)
    entries = {entry.title: entry for entry in kp.entries}
    hidden = entries["Hidden Bits"]
    assert (hidden.username, hidden.password, hidden.notes) == ("secret-user-v3", "hidden-pass-1", "secret notes v3")
    assert [version.username for version in hidden.history] == ["secret-user-v2"]
    for name in ("UserName", "URL", "Notes"):
        assert hidden._xpath(f'String/Key[text()="{name}"]/../Value', first=True).get("Protected") == "True", name
    assert [entry.title for entry in kp.find_groups(name="Logins", first=True).entries] == ["Zulu Login", "Mike Login", "Alpha Login"]
    assert entries["Alpha Login"].otp == OTP
    assert [attachment.filename for attachment in entries["Deploy Key"].attachments] == ["id_ed25519"]
    assert "BEGIN PRIVATE KEY" in entries["Passkey Site"].get_custom_property("KPEX_PASSKEY_PRIVATE_KEY_PEM")
    if keepassxc_cli:
        verify_keepassxc_lists_group(path, keepassxc_cli, PASSWORD, "Protected")


GENERATORS = (Generator("release-tour", fixture_path("release-tour.kdbx"), build, verify),)
