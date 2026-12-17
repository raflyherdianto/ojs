#!/usr/bin/env python3
"""Derive a DB- and port-isolated smoke topology from rendered production Compose."""
import json
import pathlib
import re
import sys


def require(ok, reason):
    if not ok:
        raise SystemExit("compose-isolation: " + reason)


project, secret_dir, php_image, nginx_image = sys.argv[1:]
require(re.fullmatch(r"ojs-smoke-[0-9]+-[a-f0-9]{10}", project), "unexpected project name")
secret_dir = pathlib.Path(secret_dir).resolve(strict=True)
require(secret_dir.name == "secrets" and secret_dir.parent.name.startswith("ojs-smoke."),
        "unexpected fixture secret directory")
raw = json.load(sys.stdin)
for extension in [k for k in raw if k.startswith("x-")]:
    del raw[extension]
require(set(raw) <= {"name", "services", "networks", "volumes", "secrets"}, "unexpected top-level resource")
services = raw["services"]
require(set(services) == {"php", "nginx", "scheduler", "install"}, "unexpected service set")
require(set(raw["networks"]) == {"edge", "database"}, "unexpected network set")
require(raw["networks"]["database"].get("external") is True
        and raw["networks"]["database"].get("name") == "shared-network",
        "production DB must use external shared-network")
require(not raw["networks"]["edge"].get("external"), "edge network cannot be external")
require(raw["networks"]["edge"].get("driver") == "bridge", "edge must use bridge")
volume_abi = {
    "ojs_socket": "/run/ojs-fpm", "ojs_public": "/var/www/ojs/public",
    "ojs_cache": "/var/www/ojs/cache", "ojs_private": "/var/ojs/files",
}
require(set(raw["volumes"]) == set(volume_abi), "unexpected volume set")
for volume in raw["volumes"].values():
    require(set(volume) <= {"name", "external"} and not volume.get("external"), "nonlocal volume")
secret_abi = {
    "ojs_db_password": "db_password", "ojs_app_key": "app_key", "ojs_salt": "salt",
    "ojs_db_ca": "db_ca.pem", "ojs_install_admin_password": "install_admin_password",
}
require(set(raw["secrets"]) == set(secret_abi), "unexpected secret set")
for key, name in secret_abi.items():
    secret = raw["secrets"][key]
    require(set(secret) <= {"file", "name"}, "non-file secret")
    require(pathlib.Path(secret["file"]).resolve(strict=True) == secret_dir / name,
            f"secret {key} does not point to synthetic fixture")
    require(not (secret_dir / name).is_symlink(), f"fixture secret {key} is a symlink")

expected_commands = {"php": ["fpm"], "scheduler": ["scheduler"], "install": ["install"]}
expected_mounts = {
    "php": set(volume_abi), "scheduler": set(volume_abi) - {"ojs_socket"},
    "install": set(volume_abi) - {"ojs_socket"}, "nginx": {"ojs_socket", "ojs_public"},
}
canonical = "ojs.digitalpapyruspublishing.com"
allowed_fields = {
    "build", "entrypoint", "image", "pull_policy", "platform", "cap_drop", "command", "depends_on", "environment",
    "healthcheck", "init", "networks", "ports", "profiles", "read_only", "restart", "secrets",
    "security_opt", "tmpfs", "user", "volumes", "stop_grace_period",
}
for name, svc in services.items():
    require(set(svc) <= allowed_fields, f"unsupported {name} service fields")
    require(svc.get("entrypoint") is None, f"unexpected {name} entrypoint override")
    require(svc.get("user") == "10001:10001" and svc.get("read_only") is True
            and "ALL" in svc.get("cap_drop", [])
            and "no-new-privileges:true" in svc.get("security_opt", []), f"unsafe {name} identity")
    network = "edge" if name == "nginx" else "database"
    require(set(svc["networks"]) == {network}, f"unexpected {name} network")
    for mount in svc.get("volumes", []):
        require(mount["type"] == "volume" and mount["source"] in volume_abi
                and mount["target"] == volume_abi[mount["source"]], f"unsafe {name} mount")
        if name == "nginx":
            require(mount.get("read_only") is True, "Nginx data mounts must be read-only")
    require({m["source"] for m in svc.get("volumes", [])} == expected_mounts[name],
            f"unexpected {name} volume set")
    if name == "nginx":
        ports = svc.get("ports", [])
        require(len(ports) == 1 and ports[0].get("host_ip") == "127.0.0.1"
                and ports[0].get("target") == 8080, "Nginx production port must be on loopback")
        require(not svc.get("secrets"), "Nginx cannot receive secrets")
    else:
        require(not svc.get("ports"), f"{name} must not publish ports")
        require(svc.get("command") == expected_commands[name], f"unexpected {name} command")
        env = svc["environment"]
        require(all(env.get(k) == v for k, v in {
            "OJS_BASE_URL": f"https://{canonical}", "OJS_PUBLIC_HOST": canonical,
            "OJS_DB_HOST": "postgres", "OJS_DB_PORT": "5432", "OJS_DB_NAME": "ojs",
            "OJS_DB_USER": "ojs", "PGSSLMODE": "verify-full", "PGGSSENCMODE": "disable",
            "PGSSLROOTCERT": "/run/secrets/ojs_db_ca",
        }.items()), f"unexpected {name} runtime environment")
        expected = set(secret_abi)
        if name != "install":
            expected -= {"ojs_install_admin_password"}
        require({s["source"] if isinstance(s, dict) else s for s in svc.get("secrets", [])} == expected,
                f"unexpected {name} secret mounting")
    svc.pop("ports", None)
    svc.pop("build", None)
    svc["image"] = nginx_image if name == "nginx" else php_image
    svc["pull_policy"] = "never"
    svc["restart"] = "no"
    svc["networks"] = [network]

require(services["install"].get("profiles") == ["tools"], "installer must be opt-in")
require(services["install"]["environment"].get("OJS_INSTALL_ADMIN_USERNAME") == "fixtureadmin"
        and services["install"]["environment"].get("OJS_INSTALL_ADMIN_EMAIL") == "fixture-admin@example.invalid",
        "installer must use only synthetic identity")
raw["name"] = project
raw["networks"] = {
    "edge": {"name": f"{project}_edge", "driver": "bridge", "internal": True},
    "database": {"name": f"{project}_db", "external": True},
}
raw["volumes"] = {name: {"name": f"{project}_{name}"} for name in volume_abi}
raw["secrets"] = {key: {"file": str(secret_dir / name)} for key, name in secret_abi.items()}
require("shared-network" not in json.dumps(raw), "unsafe external network remains")
json.dump(raw, sys.stdout, indent=2)
