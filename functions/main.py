import json
import math
import os
import secrets
import smtplib
import string
import tempfile
import zipfile
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText

import firebase_admin
import requests
import stripe
from firebase_admin import firestore as admin_firestore
from firebase_functions import firestore_fn, https_fn
from firebase_functions.options import set_global_options, MemoryOption, CorsOptions

set_global_options(max_instances=5)

firebase_admin.initialize_app()


@firestore_fn.on_document_created(document='users/{userId}', region='northamerica-northeast1')
def notify_new_user(event: firestore_fn.Event[firestore_fn.DocumentSnapshot]) -> None:
    data = event.data.to_dict() if event.data else {}
    email = data.get('email', 'inconnu')
    uid = event.params.get('userId', '?')

    gmail_pass = os.environ.get('GMAIL_APP_PASSWORD', '')
    if not gmail_pass:
        print('GMAIL_APP_PASSWORD non configuré — notification ignorée')
        return

    body = (
        f"Nouvel utilisateur OrignalScan 🦌\n\n"
        f"Email   : {email}\n"
        f"UID     : {uid}\n"
    )
    msg = MIMEText(body)
    msg['Subject'] = f'🦌 Nouvel utilisateur : {email}'
    msg['From'] = 'bastienbouchard@gmail.com'
    msg['To'] = 'developpementbb@gmail.com'

    try:
        with smtplib.SMTP_SSL('smtp.gmail.com', 465) as server:
            server.login('bastienbouchard@gmail.com', gmail_pass)
            server.send_message(msg)
    except Exception as e:
        print(f'Erreur envoi email: {e}')

STRIPE_WEBHOOK_SECRET = os.environ.get('STRIPE_WEBHOOK_SECRET', '')

_FEUILLETS_INDEX = None

FEUILLETS_INDEX_URL = (
    "https://raw.githubusercontent.com/bastienbouchard/EcoMap/master/assets/feuillets_index.geojson"
)


def _load_index():
    import geopandas as gpd
    global _FEUILLETS_INDEX
    if _FEUILLETS_INDEX is None:
        resp = requests.get(FEUILLETS_INDEX_URL, timeout=30)
        resp.raise_for_status()
        _FEUILLETS_INDEX = gpd.GeoDataFrame.from_features(
            resp.json()["features"], crs="EPSG:4326"
        )
    return _FEUILLETS_INDEX


def _find_feuillets(bbox):
    index = _load_index()
    return index[index.intersects(bbox)]


def _download_and_clip(lien_gpkg, bbox):
    import geopandas as gpd
    with tempfile.TemporaryDirectory() as tmp:
        zip_path = os.path.join(tmp, "feuillet.zip")
        resp = requests.get(lien_gpkg, stream=True, verify=False, timeout=300)
        resp.raise_for_status()
        with open(zip_path, "wb") as f:
            for chunk in resp.iter_content(chunk_size=1024 * 1024):
                f.write(chunk)

        with zipfile.ZipFile(zip_path, "r") as z:
            z.extractall(tmp)

        gpkg_file = next(
            os.path.join(tmp, f) for f in os.listdir(tmp) if f.endswith(".gpkg")
        )

        cols = ["type_couv", "gr_ess", "cl_age", "cl_drai", "origine", "type_eco", "superficie", "geometry"]
        gdf = gpd.read_file(gpkg_file, layer=1, bbox=bbox.bounds)
        gdf = gdf[[c for c in cols if c in gdf.columns]].copy()
        gdf = gdf[gdf["type_couv"].notna()]
        gdf = gdf.to_crs("EPSG:4326")
        gdf["geometry"] = gdf["geometry"].simplify(0.0002, preserve_topology=True)
        gdf = gdf[~gdf["geometry"].is_empty]
        return gdf


@https_fn.on_request(
    memory=MemoryOption.GB_4,
    timeout_sec=540,
    cors=CorsOptions(cors_origins="*", cors_methods=["GET"]),
)
def get_ecoforestier(req: https_fn.Request) -> https_fn.Response:
    try:
        min_lat = float(req.args.get("min_lat"))
        min_lon = float(req.args.get("min_lon"))
        max_lat = float(req.args.get("max_lat"))
        max_lon = float(req.args.get("max_lon"))
    except (TypeError, ValueError):
        return https_fn.Response(
            json.dumps({"error": "Paramètres requis: min_lat, min_lon, max_lat, max_lon"}),
            status=400,
            mimetype="application/json",
        )

    from shapely.geometry import box
    bbox = box(min_lon, min_lat, max_lon, max_lat)
    feuillets = _find_feuillets(bbox)

    if feuillets.empty:
        return https_fn.Response(
            json.dumps({"error": "Aucun feuillet pour cette zone"}),
            status=404,
            mimetype="application/json",
        )

    gdfs = []
    for _, row in feuillets.iterrows():
        try:
            gdf = _download_and_clip(row["Lien_GPKG"], bbox)
            gdfs.append(gdf)
        except Exception as e:
            print(f"Erreur feuillet {row['Feuillet250K']}: {e}")

    if not gdfs:
        return https_fn.Response(
            json.dumps({"error": "Téléchargement impossible"}),
            status=502,
            mimetype="application/json",
        )

    import geopandas as gpd
    result = gpd.pd.concat(gdfs) if len(gdfs) > 1 else gdfs[0]
    return https_fn.Response(result.to_json(), mimetype="application/json")


_TILE_SOURCES = {
    "patp": "https://servicescarto.mern.gouv.qc.ca/pes/services/Territoire/PATP_prov_WMS/MapServer/export",
    "cadastre": "https://geo.environnement.gouv.qc.ca/donnees/rest/services/Reference/Cadastre_allege/MapServer/export",
}

def _tile_to_bbox(z: int, x: int, y: int):
    n = 2 ** z
    earth = 20037508.343
    x_min = x / n * 2 * earth - earth
    x_max = (x + 1) / n * 2 * earth - earth
    y_max = earth - y / n * 2 * earth
    y_min = earth - (y + 1) / n * 2 * earth
    return x_min, y_min, x_max, y_max


@https_fn.on_request(
    timeout_sec=30,
    memory=MemoryOption.MB_256,
    cors=CorsOptions(cors_origins="*", cors_methods=["GET"]),
)
def tile_proxy(req: https_fn.Request) -> https_fn.Response:
    layer = req.args.get("layer", "")
    if layer not in _TILE_SOURCES:
        return https_fn.Response("layer invalide", status=400)
    try:
        z = int(req.args["z"])
        x = int(req.args["x"])
        y = int(req.args["y"])
    except (KeyError, ValueError):
        return https_fn.Response("z, x, y requis", status=400)

    x_min, y_min, x_max, y_max = _tile_to_bbox(z, x, y)
    url = _TILE_SOURCES[layer]
    params = {
        "bbox": f"{x_min},{y_min},{x_max},{y_max}",
        "bboxSR": "3857",
        "layers": "show:0",
        "transparent": "true",
        "format": "png32",
        "f": "image",
        "size": "256,256",
    }
    try:
        resp = requests.get(url, params=params, timeout=20, verify=False)
        if resp.status_code != 200:
            return https_fn.Response("Erreur source", status=502)
        return https_fn.Response(
            resp.content,
            status=200,
            mimetype="image/png",
            headers={"Cache-Control": "public, max-age=86400"},
        )
    except Exception as e:
        return https_fn.Response(str(e), status=502)


def _generate_gift_code() -> str:
    chars = ''.join(c for c in string.ascii_uppercase + string.digits if c not in 'IOL01')
    part1 = ''.join(secrets.choice(chars) for _ in range(4))
    part2 = ''.join(secrets.choice(chars) for _ in range(4))
    return f"ORIGNAL-{part1}-{part2}"


def _send_gift_code_email(to_email: str, code: str) -> None:
    import sib_api_v3_sdk
    from sib_api_v3_sdk.rest import ApiException

    api_key = os.environ.get('BREVO_API_KEY', '')
    if not api_key:
        print('BREVO_API_KEY non configuré — courriel ignoré')
        return

    html = f"""
    <div style="font-family:sans-serif;max-width:520px;margin:auto;padding:0;background:#0d2010;">

      <!-- En-tête -->
      <div style="padding:28px 32px 20px;text-align:center;">
        <h2 style="color:#4CAF50;margin:0 0 4px;font-size:22px;">Merci pour ton achat !</h2>
        <p style="color:#aaa;margin:0;font-size:14px;">Voici ta carte cadeau OrignalScan Pro</p>
      </div>

      <!-- Certificat cadeau -->
      <div style="padding:0 24px;">
        <img src="https://orignalscan.netlify.app/certificat-v2.png"
             width="100%" style="display:block;border-radius:12px;max-width:472px;" alt="Certificat cadeau OrignalScan Pro">
      </div>

      <!-- Code cadeau -->
      <div style="padding:24px 32px;">
        <div style="background:#1a3a1a;border:2px solid #4CAF50;border-radius:12px;padding:20px;text-align:center;margin-bottom:20px;">
          <p style="margin:0 0 8px;color:#aaa;font-size:12px;letter-spacing:1px;text-transform:uppercase;">Code cadeau</p>
          <span style="font-size:28px;font-weight:900;letter-spacing:5px;color:#fff;font-family:monospace;">{code}</span>
        </div>

        <p style="color:#ccc;font-size:13px;margin:0 0 16px;">
          Imprime le certificat ci-dessus et ecris le nom du destinataire dans le champ "Pour :".
          Il entre ce code sur la page d'activation pour debloquer OrignalScan Pro a vie.
        </p>

        <a href="https://orignalscan.netlify.app/activer.html"
           style="display:block;background:#4CAF50;color:#fff;text-align:center;padding:14px;border-radius:10px;text-decoration:none;font-weight:bold;font-size:15px;">
          Activer OrignalScan Pro
        </a>

        <p style="color:#555;font-size:11px;margin-top:20px;text-align:center;">
          Des questions ? developpementbb@gmail.com
        </p>
      </div>
    </div>
    """

    configuration = sib_api_v3_sdk.Configuration()
    configuration.api_key['api-key'] = api_key
    api_instance = sib_api_v3_sdk.TransactionalEmailsApi(sib_api_v3_sdk.ApiClient(configuration))

    text = (
        f"Merci pour ton achat OrignalScan Pro !\n\n"
        f"Ton code cadeau : {code}\n\n"
        f"Pour activer Pro, va sur : https://orignalscan.netlify.app/activer.html\n\n"
        f"Entre ce code ainsi que le courriel de ton compte OrignalScan pour activer Pro a vie.\n"
    )
    send_email = sib_api_v3_sdk.SendSmtpEmail(
        to=[{'email': to_email}],
        sender={'email': 'noreply@orignalscan.com', 'name': 'OrignalScan'},
        subject='Ton code cadeau OrignalScan Pro',
        html_content=html,
        text_content=text,
    )
    response = api_instance.send_transac_email(send_email)
    print(f'Code cadeau envoyé à {to_email} — messageId {response.message_id}')


def _send_admin_notification(buyer_email: str, code: str) -> None:
    import sib_api_v3_sdk

    api_key = os.environ.get('BREVO_API_KEY', '')
    if not api_key:
        return

    configuration = sib_api_v3_sdk.Configuration()
    configuration.api_key['api-key'] = api_key
    api_instance = sib_api_v3_sdk.TransactionalEmailsApi(sib_api_v3_sdk.ApiClient(configuration))

    send_email = sib_api_v3_sdk.SendSmtpEmail(
        to=[{'email': 'developpementbb@gmail.com'}],
        sender={'email': 'noreply@orignalscan.com', 'name': 'OrignalScan'},
        subject='Nouvelle carte cadeau vendue',
        text_content=(
            f"Nouvelle vente OrignalScan Pro\n\n"
            f"Acheteur : {buyer_email or 'inconnu'}\n"
            f"Code genere : {code}\n"
        ),
    )
    api_instance.send_transac_email(send_email)
    print('Notification admin envoyee')


@https_fn.on_request(
    timeout_sec=30,
    memory=MemoryOption.MB_256,
    region='northamerica-northeast1',
    secrets=["STRIPE_WEBHOOK_SECRET", "BREVO_API_KEY"],
)
def stripe_webhook(req: https_fn.Request) -> https_fn.Response:
    if req.method != 'POST':
        return https_fn.Response('Method not allowed', status=405)

    payload = req.data
    sig = req.headers.get('Stripe-Signature', '')

    print(f'Webhook received: payload_len={len(payload)}, sig={sig[:30] if sig else "MISSING"}')

    try:
        event = stripe.Webhook.construct_event(payload, sig, STRIPE_WEBHOOK_SECRET, tolerance=None)
    except Exception as e:
        print(f'Webhook error: {type(e).__name__}: {e}')
        return https_fn.Response(f'Error: {e}', status=400)

    email_result = 'skipped'
    if event['type'] == 'checkout.session.completed':
        session = event['data']['object']
        customer_email = (session.get('customer_details') or {}).get('email', '')

        db = admin_firestore.client()

        code = _generate_gift_code()
        while db.collection('gift_codes').where('code', '==', code).limit(1).get():
            code = _generate_gift_code()

        db.collection('gift_codes').add({
            'code': code,
            'used': False,
            'created_at': admin_firestore.SERVER_TIMESTAMP,
            'used_by': None,
            'used_at': None,
            'stripe_session_id': session.get('id', ''),
            'buyer_email': customer_email,
        })

        email_result = 'no_email'
        if customer_email:
            try:
                _send_gift_code_email(customer_email, code)
                email_result = 'sent'
            except Exception as e:
                email_result = f'error: {e}'
        print(f'Email result: {email_result}')

        try:
            _send_admin_notification(customer_email, code)
        except Exception as e:
            print(f'Admin notification error: {e}')

    return https_fn.Response(f'OK email={email_result}', status=200)


def _download_and_clip_smart(lien_gpkg, bbox_4326):
    """Télécharge le GPKG, convertit le bbox vers la CRS native via geopandas."""
    import geopandas as gpd
    from shapely.geometry import box as shp_box
    with tempfile.TemporaryDirectory() as tmp:
        zip_path = os.path.join(tmp, "feuillet.zip")
        resp = requests.get(lien_gpkg, stream=True, verify=False, timeout=300)
        resp.raise_for_status()
        with open(zip_path, "wb") as f:
            for chunk in resp.iter_content(chunk_size=1024 * 1024):
                f.write(chunk)
        with zipfile.ZipFile(zip_path, "r") as z:
            z.extractall(tmp)
        gpkg_file = next(
            os.path.join(tmp, f) for f in os.listdir(tmp) if f.endswith(".gpkg")
        )
        # Lire 1 ligne pour connaître la CRS native
        sample = gpd.read_file(gpkg_file, layer=1, rows=1)
        native_crs = sample.crs
        # Convertir le bbox EPSG:4326 → CRS native via geopandas
        bbox_gdf = gpd.GeoDataFrame(geometry=[bbox_4326], crs='EPSG:4326')
        if native_crs:
            bbox_native = bbox_gdf.to_crs(native_crs).geometry.iloc[0]
        else:
            bbox_native = bbox_4326
        cols = ["type_couv", "gr_ess", "cl_drai", "type_eco", "geometry"]
        gdf = gpd.read_file(gpkg_file, layer=1, bbox=bbox_native.bounds)
        gdf = gdf[[c for c in cols if c in gdf.columns]].copy()
        if 'type_couv' in gdf.columns:
            gdf = gdf[gdf["type_couv"].notna()]
        gdf = gdf.to_crs("EPSG:4326")
        gdf["geometry"] = gdf["geometry"].simplify(0.0002, preserve_topology=True)
        gdf = gdf[~gdf["geometry"].is_empty]
        return gdf


@https_fn.on_request(
    timeout_sec=540,
    memory=MemoryOption.GB_4,
    region='northamerica-northeast1',
    secrets=["ADMIN_MIGRATE_TOKEN"],
    cors=CorsOptions(cors_origins="*", cors_methods=["POST"]),
)
def migrate_souille_signature(req: https_fn.Request) -> https_fn.Response:
    """Migration one-shot : agrège les attributs éco de toutes les souilles
    existantes dans config/souille_signature via point-in-polygon GPKG."""
    admin_token = os.environ.get('ADMIN_MIGRATE_TOKEN', '')
    if not admin_token or req.headers.get('X-Admin-Token', '') != admin_token:
        return https_fn.Response('Unauthorized', status=401)

    import geopandas as gpd
    from shapely.geometry import Point, box

    db = admin_firestore.client()

    # 1. Collecter tous les points de souille
    points = []
    for user_doc in db.collection('users').stream():
        uid = user_doc.id
        obs_col = db.collection('users').document(uid).collection('observations')
        for s in obs_col.where('note', '==', '💧 Souille').stream():
            d = s.to_dict()
            lat, lon = d.get('lat'), d.get('lon')
            if lat is not None and lon is not None:
                points.append({'lat': float(lat), 'lon': float(lon)})

    debug = {'points_found': len(points)}

    if not points:
        return https_fn.Response(
            json.dumps({'migrated': 0, 'skipped': 0}),
            status=200, mimetype='application/json'
        )

    # 2. Trouver les feuillets uniques couvrant ces points
    index = _load_index()
    debug['index_len'] = len(index)
    debug['index_bounds'] = list(index.total_bounds) if not index.empty else []
    debug['index_cols'] = list(index.columns)

    if not index.empty and points:
        sample = points[0]
        pt_test = Point(sample['lon'], sample['lat'])
        debug['sample_pt'] = {'lon': sample['lon'], 'lat': sample['lat']}
        debug['sample_contains'] = int(index[index.contains(pt_test)].shape[0])
        debug['sample_intersects'] = int(index[index.intersects(pt_test)].shape[0])

    feuillet_points: dict = {}
    skipped = 0
    for pt in points:
        pt_geom = Point(pt['lon'], pt['lat'])
        matches = index[index.intersects(pt_geom)]
        if matches.empty:
            skipped += 1
            continue
        feuillet_id = matches.iloc[0]['Feuillet250K']
        lien = matches.iloc[0]['Lien_GPKG']
        feuillet_points.setdefault((feuillet_id, lien), []).append(pt)

    debug['feuillets_found'] = len(feuillet_points)
    debug['skipped_no_feuillet'] = skipped

    if not feuillet_points:
        return https_fn.Response(
            json.dumps({'migrated': 0, 'skipped': skipped, 'debug': debug}),
            status=200, mimetype='application/json'
        )

    # 3. Traiter par lots de 5 feuillets (paramètre offset pour reprendre)
    import pandas as pd
    offset = int(req.args.get('offset', 0))
    batch_size = 5
    all_items = list(feuillet_points.items())
    batch = all_items[offset: offset + batch_size]
    debug['total_feuillets'] = len(all_items)
    debug['offset'] = offset
    debug['batch'] = [fid for (fid, _), _ in batch]

    updates_batch: dict = {}
    total = 0
    empty_gdfs = 0
    no_match = 0

    for (feuillet_id, lien), pts in batch:
        try:
            lons = [p['lon'] for p in pts]
            lats = [p['lat'] for p in pts]
            bbox = box(min(lons) - 0.01, min(lats) - 0.01,
                       max(lons) + 0.01, max(lats) + 0.01)
            gdf = _download_and_clip_smart(lien, bbox)
            if gdf.empty:
                empty_gdfs += 1
                skipped += len(pts)
                continue

            # sjoin pour tous les points du feuillet d'un coup
            pts_gdf = gpd.GeoDataFrame(
                pts,
                geometry=[Point(p['lon'], p['lat']) for p in pts],
                crs='EPSG:4326'
            )
            joined = gpd.sjoin(
                pts_gdf,
                gdf[['geometry', 'cl_drai', 'gr_ess', 'type_eco']],
                how='left', predicate='within'
            )
            for _, row in joined.iterrows():
                if pd.isna(row.get('index_right', float('nan'))):
                    no_match += 1
                    skipped += 1
                    continue
                drain_raw = row.get('cl_drai')
                try:
                    drain = int(drain_raw) if drain_raw is not None else -1
                except (ValueError, TypeError):
                    drain = -1
                ess = str(row.get('gr_ess') or '').upper()
                type_eco = str(row.get('type_eco') or '')
                eco = type_eco[:2].upper() if len(type_eco) >= 2 else ''
                updates_batch['total'] = updates_batch.get('total', 0) + 1
                if drain >= 0:
                    updates_batch['drain_sum'] = updates_batch.get('drain_sum', 0) + drain
                    updates_batch['drain_count'] = updates_batch.get('drain_count', 0) + 1
                if ess:
                    updates_batch[f'ess_counts.{ess}'] = updates_batch.get(f'ess_counts.{ess}', 0) + 1
                if eco:
                    updates_batch[f'eco_counts.{eco}'] = updates_batch.get(f'eco_counts.{eco}', 0) + 1
                total += 1
        except Exception as e:
            debug.setdefault('errors', []).append(f'{feuillet_id}: {type(e).__name__}: {str(e)[:200]}')
            skipped += len(pts)

    debug['empty_gdfs'] = empty_gdfs
    debug['no_match_pts'] = no_match
    next_offset = offset + batch_size
    debug['next_offset'] = next_offset if next_offset < len(all_items) else None

    if updates_batch:
        # Reconstruct nested structure from dot-notation keys
        final: dict = {}
        for k, v in updates_batch.items():
            parts = k.split('.')
            if len(parts) == 1:
                final[k] = v
            else:
                final.setdefault(parts[0], {})[parts[1]] = v
        db.collection('config').doc('souille_signature').set(final, merge=True)

    return https_fn.Response(
        json.dumps({'migrated': total, 'skipped': skipped, 'debug': debug}),
        status=200, mimetype='application/json'
    )


@https_fn.on_request(
    timeout_sec=30,
    memory=MemoryOption.MB_256,
    region='northamerica-northeast1',
    cors=CorsOptions(cors_origins="*", cors_methods=["POST", "OPTIONS"]),
)
def activate_gift_code(req: https_fn.Request) -> https_fn.Response:
    """Valide un code cadeau et active la version PRO pour le compte correspondant."""
    if req.method == 'OPTIONS':
        return https_fn.Response('', status=204)
    if req.method != 'POST':
        return https_fn.Response('Method not allowed', status=405)

    try:
        body = req.get_json(silent=True) or {}
        code = (body.get('code') or '').strip().upper()
        email = (body.get('email') or '').strip().lower()
    except Exception:
        return https_fn.Response(json.dumps({'error': 'Requête invalide'}),
                                 status=400, mimetype='application/json')

    if not code or not email:
        return https_fn.Response(json.dumps({'error': 'Code et courriel requis'}),
                                 status=400, mimetype='application/json')

    db = admin_firestore.client()

    # 1. Vérifier que le code existe et n'est pas déjà utilisé
    results = db.collection('gift_codes').where('code', '==', code).limit(1).get()
    if not results:
        return https_fn.Response(json.dumps({'error': 'Code invalide'}),
                                 status=400, mimetype='application/json')

    code_doc = results[0]
    code_data = code_doc.to_dict()
    if code_data.get('used'):
        return https_fn.Response(json.dumps({'error': 'Ce code a déjà été utilisé'}),
                                 status=400, mimetype='application/json')

    # 2. Trouver l'utilisateur par courriel
    from firebase_admin import auth as admin_auth
    try:
        user = admin_auth.get_user_by_email(email)
    except admin_auth.UserNotFoundError:
        return https_fn.Response(json.dumps({'error': 'Aucun compte trouvé pour ce courriel — créez votre compte dans l\'app d\'abord'}),
                                 status=404, mimetype='application/json')
    except Exception as e:
        return https_fn.Response(json.dumps({'error': f'Erreur: {e}'}),
                                 status=500, mimetype='application/json')

    uid = user.uid

    # 3. Activer le PRO
    db.collection('users').document(uid).set({'premium': True}, merge=True)

    # 4. Marquer le code comme utilisé
    code_doc.reference.update({
        'used': True,
        'used_by': email,
        'used_uid': uid,
        'used_at': admin_firestore.SERVER_TIMESTAMP,
    })

    print(f'Code {code} activé pour {email} (uid={uid})')
    return https_fn.Response(
        json.dumps({'success': True, 'message': 'OrignalScan Pro activé avec succès !'}),
        status=200, mimetype='application/json'
    )
