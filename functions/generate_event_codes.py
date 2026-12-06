"""
Génère N codes cadeaux pour un événement et les enregistre dans Firestore.
Usage: python generate_event_codes.py --n 50 --event "Team Rack Hunter 2027"

Nécessite: pip install firebase-admin
Credentials: définir GOOGLE_APPLICATION_CREDENTIALS ou utiliser gcloud auth
"""
import argparse
import secrets
import string
import datetime

import firebase_admin
from firebase_admin import credentials, firestore


def generate_code(prefix: str = "TRH2027") -> str:
    chars = ''.join(c for c in string.ascii_uppercase + string.digits if c not in 'IOL01')
    part1 = ''.join(secrets.choice(chars) for _ in range(4))
    part2 = ''.join(secrets.choice(chars) for _ in range(4))
    return f"{prefix}-{part1}-{part2}"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--n', type=int, default=50, help='Nombre de codes à générer')
    parser.add_argument('--event', type=str, default='Team Rack Hunter 2027')
    parser.add_argument('--prefix', type=str, default='TRH2027')
    args = parser.parse_args()

    firebase_admin.initialize_app()
    db = firestore.client()

    codes = []
    existing = set()

    # Charger les codes existants pour éviter les doublons
    for doc in db.collection('gift_codes').stream():
        existing.add(doc.to_dict().get('code', ''))

    generated = 0
    while generated < args.n:
        code = generate_code(args.prefix)
        if code in existing:
            continue
        existing.add(code)

        db.collection('gift_codes').add({
            'code': code,
            'used': False,
            'created_at': firestore.SERVER_TIMESTAMP,
            'used_by': None,
            'used_at': None,
            'event': args.event,
            'buyer_email': None,
            'stripe_session_id': None,
        })

        codes.append(code)
        generated += 1
        print(f"[{generated}/{args.n}] {code}")

    print(f"\n✅ {args.n} codes générés pour « {args.event} »")
    print("\nListe des codes :")
    for c in codes:
        print(f"  {c}")

    # Sauvegarder dans un fichier texte
    filename = f"codes_{args.event.replace(' ', '_')}_{datetime.date.today()}.txt"
    with open(filename, 'w') as f:
        f.write(f"Codes cadeaux — {args.event}\n")
        f.write(f"Générés le {datetime.date.today()}\n")
        f.write("=" * 40 + "\n\n")
        for c in codes:
            f.write(f"{c}\n")
    print(f"\nFichier sauvegardé : {filename}")


if __name__ == '__main__':
    main()
