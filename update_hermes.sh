#!/bin/bash
set -e
cd /root/hermes
STAMP=$(date +%Y%m%d_%H%M%S)
mkdir -p backups
cp config.py agent.py hermes.py "backups/" 2>/dev/null || true
echo "Backup: backups/ (timestamp $STAMP)"

cat > config.py << 'HERMES_FILE_EOF'
"""Configuración central de Hermes. Todo se carga desde variables de entorno."""
import os


def _require(name: str) -> str:
    val = os.environ.get(name)
    if not val:
        raise RuntimeError(
            f"Falta la variable de entorno obligatoria: {name}. "
            f"Revisa tu archivo .env (ver .env.example)."
        )
    return val


# --- Claude / API ---
ANTHROPIC_API_KEY = _require("ANTHROPIC_API_KEY")
HERMES_MODEL = os.environ.get("HERMES_MODEL", "claude-opus-4-8")
MAX_TOKENS = int(os.environ.get("HERMES_MAX_TOKENS", "4096"))
MAX_STEPS = int(os.environ.get("HERMES_MAX_STEPS", "12"))  # tope de pasos de tools por turno
HERMES_EFFORT = os.environ.get("HERMES_EFFORT", "medium")  # low / medium / high — controla velocidad vs reflexión

# --- Telegram ---
TELEGRAM_BOT_TOKEN = _require("TELEGRAM_BOT_TOKEN")
# IMPORTANTE: solo estos chat_id pueden usar a Hermes (tiene shell + commits + DB).
ALLOWED_CHAT_IDS = {
    x.strip() for x in os.environ.get("TELEGRAM_ALLOWED_CHAT_IDS", "").split(",") if x.strip()
}

# --- Herramientas externas (opcionales: si faltan, esa tool simplemente reporta error) ---
RAILWAY_API_TOKEN = os.environ.get("RAILWAY_API_TOKEN", "")
SUPABASE_URL = os.environ.get("SUPABASE_URL", "")
SUPABASE_KEY = os.environ.get("SUPABASE_SERVICE_KEY", "")
GITHUB_TOKEN = os.environ.get("GITHUB_TOKEN", "")

# --- Comportamiento ---
SHELL_TIMEOUT = int(os.environ.get("SHELL_TIMEOUT", "120"))      # segundos
HISTORY_LIMIT = int(os.environ.get("HERMES_HISTORY_LIMIT", "40"))  # turnos de memoria a cargar
HERMES_FILE_EOF

cat > agent.py << 'HERMES_FILE_EOF'
"""El loop de agente real: Claude Opus 4.8 + ejecución de herramientas de verdad.

Este es el pedazo que faltaba en la versión vieja. Aquí:
  1. Mandamos el mensaje + las tools a Claude.
  2. Si Claude pide usar una tool (stop_reason == 'tool_use'), la EJECUTAMOS de verdad.
  3. Le regresamos el resultado real y repetimos.
  4. Terminamos cuando Claude da su respuesta final (stop_reason == 'end_turn').

El callback `progress` permite reportar al usuario lo que Hermes está haciendo
en cada paso (pensando, ejecutando tools) para que la espera no se sienta vacía.
"""
from anthropic import Anthropic

from config import ANTHROPIC_API_KEY, HERMES_MODEL, MAX_TOKENS, MAX_STEPS, HERMES_EFFORT
from system_prompt import SYSTEM_PROMPT
from tools import TOOL_SCHEMAS, dispatch
from memory import load_history, save_turn

client = Anthropic(api_key=ANTHROPIC_API_KEY)


def run_agent(chat_id, user_text, progress=None):
    progress = progress or (lambda m: None)

    history = load_history(chat_id)
    messages = [{"role": h["role"], "content": h["content"]} for h in history]
    messages.append({"role": "user", "content": user_text})

    steps = 0
    final_text = ""

    while True:
        progress("🧠 Pensando..." if steps == 0 else "🧠 Procesando resultado...")

        resp = client.messages.create(
            model=HERMES_MODEL,
            max_tokens=MAX_TOKENS,
            system=SYSTEM_PROMPT,
            tools=TOOL_SCHEMAS,
            messages=messages,
            extra_body={"effort": HERMES_EFFORT},
        )

        if resp.stop_reason == "tool_use":
            messages.append({"role": "assistant", "content": resp.content})

            tool_results = []
            for block in resp.content:
                if block.type == "tool_use":
                    progress(f"🔧 Ejecutando {block.name}...")
                    result = dispatch(block.name, block.input)
                    tool_results.append({
                        "type": "tool_result",
                        "tool_use_id": block.id,
                        "content": str(result)[:8000],
                    })

            messages.append({"role": "user", "content": tool_results})
            steps += 1
            if steps >= MAX_STEPS:
                final_text = (
                    "⚠️ Me detuve tras demasiados pasos seguidos para no irme en bucle. "
                    "Dime si quieres que continúe."
                )
                break
            continue

        final_text = "".join(b.text for b in resp.content if b.type == "text").strip()
        break

    save_turn(chat_id, "user", user_text)
    save_turn(chat_id, "assistant", final_text)
    return final_text
HERMES_FILE_EOF

cat > hermes.py << 'HERMES_FILE_EOF'
"""Hermes — entrada principal. Bot de Telegram por long-polling.

Seguridad: como Hermes tiene shell + commits + acceso a DB, SOLO responde a los
chat_id en TELEGRAM_ALLOWED_CHAT_IDS. Si la lista está vacía, no trabaja: te dice
tu chat_id para que lo agregues y reinicies.

Feedback en vivo: mientras Hermes piensa o ejecuta tools, va editando un mensaje
en Telegram para mostrarte qué está haciendo en cada momento. La espera ya no
se siente vacía.
"""
import time
import traceback

import requests

from config import TELEGRAM_BOT_TOKEN, ALLOWED_CHAT_IDS
from agent import run_agent

TG = f"https://api.telegram.org/bot{TELEGRAM_BOT_TOKEN}"


def send(chat_id, text):
    """Manda un mensaje y devuelve su message_id (para editarlo después)."""
    text = text or "(sin respuesta)"
    last_id = None
    for i in range(0, len(text), 4000):
        try:
            r = requests.post(
                f"{TG}/sendMessage",
                json={"chat_id": chat_id, "text": text[i:i + 4000]},
                timeout=30,
            ).json()
            last_id = r.get("result", {}).get("message_id")
        except Exception as e:
            print("send error:", e)
    return last_id


def edit(chat_id, message_id, text):
    """Edita un mensaje ya enviado para mostrar progreso en vivo."""
    if not message_id:
        return
    try:
        requests.post(
            f"{TG}/editMessageText",
            json={"chat_id": chat_id, "message_id": message_id, "text": text[:4000]},
            timeout=30,
        )
    except Exception as e:
        print("edit error:", e)


def handle(msg):
    chat_id = str(msg["chat"]["id"])
    text = msg.get("text", "")

    if not ALLOWED_CHAT_IDS:
        send(chat_id,
             f"🔒 Hermes está sin autorizar.\nTu chat_id es: {chat_id}\n"
             f"Agrégalo a TELEGRAM_ALLOWED_CHAT_IDS en el .env y reinicia el servicio.")
        return

    if chat_id not in ALLOWED_CHAT_IDS:
        send(chat_id, "🔒 No autorizado.")
        return

    if text.strip() in ("/start", "/help"):
        send(chat_id, "Hola, soy Hermes 🚀. Dime qué necesitas de la agencia y lo ejecuto.")
        return

    # Mensaje de estado que vamos editando conforme Hermes avanza
    status_id = send(chat_id, "🧠 Pensando...")

    def progress(message):
        edit(chat_id, status_id, message)

    reply = run_agent(chat_id, text, progress=progress)
    send(chat_id, reply)


def main():
    offset = None
    print("Hermes en línea. Esperando mensajes de Telegram...")
    while True:
        try:
            r = requests.get(
                f"{TG}/getUpdates",
                params={"timeout": 30, "offset": offset},
                timeout=40,
            ).json()
            for upd in r.get("result", []):
                offset = upd["update_id"] + 1
                msg = upd.get("message") or upd.get("edited_message")
                if not msg or "text" not in msg:
                    continue
                try:
                    handle(msg)
                except Exception as e:
                    chat_id = str(msg["chat"]["id"])
                    send(chat_id, f"❌ Error: {e}")
                    traceback.print_exc()
        except Exception as e:
            print("poll error:", e)
            time.sleep(3)


if __name__ == "__main__":
    main()
HERMES_FILE_EOF

# Agregar HERMES_EFFORT al .env si no existe
if ! grep -q "^HERMES_EFFORT=" /root/hermes/.env; then
    echo "HERMES_EFFORT=medium" >> /root/hermes/.env
    echo "Agregado HERMES_EFFORT=medium al .env"
else
    echo ".env ya tenia HERMES_EFFORT"
fi

echo ""
echo "=== Update aplicado. Reinicia Hermes ==="
echo "Si Hermes esta corriendo, presiona Ctrl+C donde corre y arranca de nuevo con:"
echo "  cd /root/hermes && set -a && source .env && set +a && ./venv/bin/python hermes.py"
