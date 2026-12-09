#!/usr/bin/env python3
"""ovh-dns : gestion des enregistrements A/AAAA/CNAME d'une zone DNS OVH.

Chaque nouveau service du homelab reçoit un sous-domaine pointant vers l'IP publique ;
Traefik obtient ensuite son certificat Let's Encrypt automatiquement.

Identifiants : jamais dans le code. Le module `ovh` lit les variables d'environnement
OVH_ENDPOINT, OVH_APPLICATION_KEY, OVH_APPLICATION_SECRET, OVH_CONSUMER_KEY,
ou à défaut le fichier ~/.ovh.conf (chmod 600).

Exemples :
  ovh-dns.py list
  ovh-dns.py add gitlab                 # A gitlab.<zone> -> $DNS_DEFAULT_TARGET
  ovh-dns.py add media 203.0.113.10
  ovh-dns.py add www --type CNAME --target example.com.
  ovh-dns.py del media
  ovh-dns.py add test --dry-run
"""

import argparse
import os
import sys

try:
    import ovh  # python-ovh
except ImportError:  # pragma: no cover
    sys.exit("module 'ovh' manquant : pip install ovh (voir setup-ovh-dns.sh)")

ZONE = os.environ.get("DNS_ZONE", "example.com")
DEFAULT_TARGET = os.environ.get("DNS_DEFAULT_TARGET", "203.0.113.10")
DEFAULT_TTL = int(os.environ.get("DNS_TTL", "300"))


def client() -> "ovh.Client":
    conf = os.path.expanduser("~/.ovh.conf")
    if os.environ.get("OVH_APPLICATION_KEY") or not os.path.exists(conf):
        return ovh.Client()  # variables d'environnement
    return ovh.Client(config_file=conf)


def find(c, sub: str, rtype: str) -> list:
    return c.get(f"/domain/zone/{ZONE}/record", fieldType=rtype, subDomain=sub)


def refresh(c, dry: bool) -> None:
    if not dry:
        c.post(f"/domain/zone/{ZONE}/refresh")
    print(f"zone {ZONE} rafraîchie" + (" (simulation)" if dry else ""))


def cmd_list(c, _args) -> int:
    print(f"{'ID':<12} {'TYPE':<6} {'SOUS-DOMAINE':<32} CIBLE")
    for rid in c.get(f"/domain/zone/{ZONE}/record"):
        r = c.get(f"/domain/zone/{ZONE}/record/{rid}")
        print(f"{rid:<12} {r['fieldType']:<6} {(r['subDomain'] or '@'):<32} {r['target']}")
    return 0


def cmd_add(c, args) -> int:
    target = args.target or args.ip or DEFAULT_TARGET
    existing = find(c, args.sub, args.type)
    if existing:
        # Idempotent : si l'enregistrement existe avec la bonne cible, rien à faire.
        cur = c.get(f"/domain/zone/{ZONE}/record/{existing[0]}")
        if cur["target"] == target:
            print(f"déjà présent : {args.sub}.{ZONE} {args.type} {target}")
            return 0
        print(f"existe avec une autre cible ({cur['target']}) : utiliser del puis add", file=sys.stderr)
        return 1
    print(f"ajout : {args.sub}.{ZONE} {args.type} {target} (TTL {args.ttl})")
    if not args.dry_run:
        c.post(f"/domain/zone/{ZONE}/record", fieldType=args.type,
               subDomain=args.sub, target=target, ttl=args.ttl)
    refresh(c, args.dry_run)
    return 0


def cmd_del(c, args) -> int:
    ids = find(c, args.sub, args.type)
    if not ids:
        print(f"aucun enregistrement {args.type} pour {args.sub}.{ZONE}")
        return 0
    for rid in ids:
        print(f"suppression : {args.sub}.{ZONE} {args.type} (id {rid})")
        if not args.dry_run:
            c.delete(f"/domain/zone/{ZONE}/record/{rid}")
    refresh(c, args.dry_run)
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=f"DNS OVH pour la zone {ZONE}")
    sp = p.add_subparsers(dest="cmd", required=True)
    sp.add_parser("list", help="lister les enregistrements")
    for name in ("add", "del"):
        s = sp.add_parser(name)
        s.add_argument("sub", help="sous-domaine (ex. gitlab, '*.apps')")
        if name == "add":
            s.add_argument("ip", nargs="?", help=f"cible A (défaut {DEFAULT_TARGET})")
            s.add_argument("--target", help="cible explicite (CNAME, AAAA)")
            s.add_argument("--ttl", type=int, default=DEFAULT_TTL)
        s.add_argument("--type", default="A", choices=["A", "AAAA", "CNAME"])
        s.add_argument("--dry-run", action="store_true")
    args = p.parse_args()
    c = client()
    return {"list": cmd_list, "add": cmd_add, "del": cmd_del}[args.cmd](c, args)


if __name__ == "__main__":
    sys.exit(main())
