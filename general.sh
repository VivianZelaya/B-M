#!/usr/bin/env bash
# install_docconvert.sh
# Script para Rocky Linux: instala nginx, Python virtualenv, LibreOffice, crea app Flask (docx->pdf),
# config systemd (gunicorn), configura nginx y firewall. Hecho para usarse en /srv/docconvert
# Ejecutar como root (o con sudo).
set -euo pipefail
IFS=$'\n\t'

# ---------- CONFIG ----------
APP_USER="docconvert"
APP_GROUP="docconvert"
APP_BASE="/srv/docconvert"
APP_APPDIR="${APP_BASE}/app"
UPLOADS_DIR="${APP_BASE}/uploads"
OUTPUTS_DIR="${APP_BASE}/outputs"
VENV_DIR="${APP_BASE}/venv"
GUNICORN_BIND="127.0.0.1:8000"
WORKERS=3
SERVER_NAME="_"   # Cambia por tu dominio si tienes (ej: midominio.com)
MAX_UPLOAD_MB=50
# ----------------------------

if [ "$(id -u)" -ne 0 ]; then
  echo "Ejecuta este script como root. Usa: sudo $0"
  exit 1
fi

echo "=== 1) Actualizando sistema e instalando paquetes base ==="
dnf -y update
dnf -y install epel-release || true
dnf -y install nginx python3 python3-venv python3-pip git which firewalld

echo "=== 2) Instalando LibreOffice (puede tardar) ==="
# En Rocky suele haber paquete 'libreoffice'. Si falla, advertimos.
if ! dnf -y install libreoffice; then
  echo "¡Atención! No se pudo instalar 'libreoffice' desde repos. Intenta descargar RPMs oficiales o usa flatpak."
fi

echo "=== 3) Creando usuario y estructura de carpetas ==="
# Crear grupo/usuario si no existen
if ! id -u "${APP_USER}" >/dev/null 2>&1; then
  useradd --system --create-home --home-dir "${APP_BASE}" --shell /sbin/nologin --user-group "${APP_USER}"
  echo "Usuario ${APP_USER} creado."
fi

mkdir -p "${APP_APPDIR}"
mkdir -p "${UPLOADS_DIR}"
mkdir -p "${OUTPUTS_DIR}"
mkdir -p "${APP_BASE}/logs"

chown -R ${APP_USER}:${APP_GROUP} "${APP_BASE}"
chmod -R 750 "${APP_BASE}"

echo "=== 4) Creando virtualenv e instalando dependencias Python ==="
# crear virtualenv
python3 -m venv "${VENV_DIR}"
# activar e instalar
"${VENV_DIR}/bin/pip" install --upgrade pip setuptools wheel
"${VENV_DIR}/bin/pip" install flask gunicorn werkzeug

echo "=== 5) Creando archivos de la app (Flask) ==="
# app structure
cat > "${APP_APPDIR}/app.py" <<'PYAPP'
import os
import subprocess
import uuid
from pathlib import Path
from flask import Flask, request, send_file, render_template, abort
from werkzeug.utils import secure_filename

UPLOAD_FOLDER = Path("/srv/docconvert/uploads")
OUTPUT_FOLDER = Path("/srv/docconvert/outputs")
ALLOWED_EXT = {".doc", ".docx"}

UPLOAD_FOLDER.mkdir(parents=True, exist_ok=True)
OUTPUT_FOLDER.mkdir(parents=True, exist_ok=True)

app = Flask(__name__)
app.config['MAX_CONTENT_LENGTH'] = 50 * 1024 * 1024  # 50 MB (ajustable)

def allowed(filename):
    return Path(filename).suffix.lower() in ALLOWED_EXT

@app.route("/", methods=["GET"])
def index():
    return render_template("index.html")

@app.route("/convert", methods=["POST"])
def convert():
    if 'docfile' not in request.files:
        return "No file part", 400
    f = request.files['docfile']
    if f.filename == '':
        return "No selected file", 400
    if not allowed(f.filename):
        return "Tipo de archivo no permitido", 400

    filename = secure_filename(f.filename)
    unique = uuid.uuid4().hex
    src_path = UPLOAD_FOLDER / f"{unique}_{filename}"
    f.save(src_path)

    try:
        subprocess.run([
            "libreoffice", "--headless",
            "--convert-to", "pdf",
            "--outdir", str(OUTPUT_FOLDER),
            str(src_path)
        ], check=True, timeout=180)
    except subprocess.CalledProcessError as e:
        return f"Error en conversión: {e}", 500
    except subprocess.TimeoutExpired:
        return "La conversión tomó demasiado tiempo", 500

    out_name = Path(filename).with_suffix(".pdf").name
    out_path = OUTPUT_FOLDER / out_name
    if not out_path.exists():
        matches = list(OUTPUT_FOLDER.glob(f"*{Path(filename).stem}*.pdf"))
        if matches:
            out_path = matches[0]
        else:
            return "No se encontró el PDF generado", 500

    return send_file(out_path, as_attachment=True, download_name=out_path.name)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8000)
PYAPP

mkdir -p "${APP_APPDIR}/templates"
cat > "${APP_APPDIR}/templates/index.html" <<'HTML'
<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>DOCX → PDF</title>
  <style>
    body { font-family: Arial, sans-serif; margin: 40px; }
    form { margin-top: 20px; }
  </style>
</head>
<body>
  <h1>Convertir Word (.docx/.doc) a PDF</h1>
  <form method="post" action="/convert" enctype="multipart/form-data">
    <label>Selecciona un archivo .doc o .docx (max 50MB):</label><br><br>
    <input type="file" name="docfile" accept=".doc,.docx" required>
    <button type="submit">Convertir</button>
  </form>
  <p style="margin-top:20px; font-size:0.9em; color:#666;">
    Servicio simple de conversión usando LibreOffice en modo headless.
  </p>
</body>
</html>
HTML

chown -R ${APP_USER}:${APP_GROUP} "${APP_APPDIR}"
chmod -R 750 "${APP_APPDIR}"

echo "=== 6) Ajustando permisos en directorios uploads/outputs ==="
chown -R ${APP_USER}:${APP_GROUP} "${UPLOADS_DIR}" "${OUTPUTS_DIR}"
chmod -R 750 "${UPLOADS_DIR}" "${OUTPUTS_DIR}"

echo "=== 7) Creando service unit systemd para gunicorn ==="
cat > /etc/systemd/system/docconvert.service <<SYSTEMD
[Unit]
Description=DocConvert Flask app (gunicorn)
After=network.target

[Service]
User=${APP_USER}
Group=${APP_GROUP}
WorkingDirectory=${APP_BASE}
Environment="PATH=${VENV_DIR}/bin"
ExecStart=${VENV_DIR}/bin/gunicorn -w ${WORKERS} -b ${GUNICORN_BIND} app.app:app
Restart=on-failure
TimeoutStopSec=20

[Install]
WantedBy=multi-user.target
SYSTEMD

echo "Recargando systemd, habilitando y arrancando servicio..."
systemctl daemon-reload
systemctl enable --now docconvert.service

echo "=== 8) Configurando nginx (reverse proxy) ==="
NGINX_CONF="/etc/nginx/conf.d/docconvert.conf"
cat > "${NGINX_CONF}" <<NGINX
server {
    listen 80;
    server_name ${SERVER_NAME};

    client_max_body_size ${MAX_UPLOAD_MB}M;

    access_log /var/log/nginx/docconvert.access.log;
    error_log  /var/log/nginx/docconvert.error.log;

    location / {
        proxy_pass http://${GUNICORN_BIND};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
NGINX

nginx -t
systemctl enable --now nginx

echo "=== 9) Firewall (firewalld) ==="
if systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-service=http || true
  firewall-cmd --permanent --add-service=https || true
  firewall-cmd --reload || true
else
  echo "firewalld no activo. Si usas otro firewall, abre el puerto 80/443 manualmente."
fi

echo "=== 10) SELinux: diagnóstico rápido (opcional) ==="
if command -v getenforce >/dev/null 2>&1; then
  SEL=$(getenforce)
  echo "SELinux en modo: ${SEL}"
  if [ "${SEL}" = "Enforcing" ] || [ "${SEL}" = "enforcing" ]; then
    echo "Si tienes problemas con la conversión (libreoffice no ejecuta), prueba:"
    echo "  1) Ver logs: sudo journalctl -u docconvert -e"
    echo "  2) Mirar /var/log/audit/audit.log y usar audit2allow para localizar denegaciones."
    echo "  3) Temporal: sudo setenforce 0  # (NO recomendado en prod, solo para debug)"
    echo "Si quieres, puedo ayudarte a generar reglas SELinux personalizadas según los errores."
  fi
fi

echo "=== 11) Final - comprobaciones iniciales ==="
echo "- Estado service: systemctl status docconvert --no-pager"
echo "- Logs: journalctl -u docconvert -f"
echo "- Nginx logs: tail -n 40 /var/log/nginx/docconvert.error.log"
echo ""
echo "La app debería estar disponible en http://<IP_DEL_SERVIDOR>/"
echo "Prueba subir un .docx y ver si convierte correctamente."

# Small test: check libreoffice presence
if command -v libreoffice >/dev/null 2>&1 || command -v soffice >/dev/null 2>&1; then
  echo "LibreOffice está instalado."
else
  echo "¡Atención! No encontré 'libreoffice' o 'soffice' en PATH. Instálalo manualmente si falta."
fi

echo "=== FIN del script ==="
