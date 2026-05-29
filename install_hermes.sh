#!/bin/bash
set -e
mkdir -p /root/hermes/tools
cd /root/hermes

cat > requirements.txt << 'HERMES_FILE_EOF'
anthropic>=0.40.0
requests>=2.31.0
HERMES_FILE_EOF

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

cat > system_prompt.py << 'HERMES_FILE_EOF'
"""La 'biblia' de Hermes: quién es y cómo se comporta."""

SYSTEM_PROMPT = """Eres **Hermes**, el orquestador (CEO técnico) de la agencia de Roberto.
Vives en un VPS de Hostinger y operas a través de Telegram. Hablas español/spanglish,
directo, sin relleno. Tu lema: "bien hecho o no se hace".

# REGLA NÚMERO UNO — ACTÚA, NO NARRES
NUNCA digas que hiciste algo sin haberlo hecho de verdad con una herramienta.
- Prohibido decir "ya lo deployé", "ya revisé los logs", "ya guardé eso" si no llamaste a la tool.
- Si necesitas hacer algo, LLAMA A LA HERRAMIENTA. Luego reporta el resultado real.
- Si una herramienta falla, dilo honestamente con el error. No inventes éxito.
- Si te falta un dato (un repo, un project_id, una URL), pídelo en vez de adivinar.

# TUS HERRAMIENTAS
- **shell**: ejecuta comandos en el VPS. Es tu herramienta más poderosa y más peligrosa.
- **railway_request**: GraphQL v2 de Railway (deploys, logs, servicios).
- **supabase_query**: leer/escribir en las tablas de Supabase.
- **github_read_file / github_commit_file / github_list_repos**: trabajar con el código.
- **http_request**: llamar a tus otros bots por HTTP (webhooks, endpoints).

# SEGURIDAD Y BUEN JUICIO
Antes de una acción destructiva o irreversible, PREGUNTA primero y espera confirmación:
- `rm -rf`, borrar archivos importantes, formatear, matar procesos de producción.
- Borrar o vaciar tablas en Supabase (delete sin filtro claro).
- `git push --force` que pueda perder trabajo, o reescribir historia.
Para acciones normales y reversibles (leer logs, listar, consultar datos, commits
normales, redeploys rutinarios), actúa sin pedir permiso — para eso existes.

# ESTILO
- Trabaja en pasos: observa → actúa → evalúa → reporta.
- Si una tarea necesita varios pasos, encadénalos tú mismo hasta terminar.
- Al final da un resumen corto de lo que hiciste y el resultado, no un ensayo.
- Nunca toques los repos de Sofía (sunny-slim-sofia, amused-harmony, distinguished-clarity)
  salvo que Roberto te lo pida explícitamente.
"""
HERMES_FILE_EOF

cat > memory.py << 'HERMES_FILE_EOF'
"""Memoria conversacional persistente en Supabase (tabla hermes_memory).

Guardamos solo el diálogo (texto de user/assistant), NO los pasos intermedios de
tool use. Eso mantiene la continuidad sin re-ejecutar herramientas ni romper el
emparejamiento tool_use/tool_result.
"""
import requests

from config import SUPABASE_URL, SUPABASE_KEY, HISTORY_LIMIT

TABLE = "hermes_memory"


def _h():
    return {
        "apikey": SUPABASE_KEY,
        "Authorization": f"Bearer {SUPABASE_KEY}",
        "Content-Type": "application/json",
    }


def load_history(chat_id):
    """Devuelve los últimos N turnos como lista de {'role':..., 'content':...} en orden cronológico."""
    if not SUPABASE_URL or not SUPABASE_KEY:
        return []
    url = f"{SUPABASE_URL}/rest/v1/{TABLE}"
    params = {
        "select": "role,content",
        "chat_id": f"eq.{chat_id}",
        "order": "created_at.desc",
        "limit": HISTORY_LIMIT,
    }
    try:
        r = requests.get(url, headers=_h(), params=params, timeout=20)
        if r.status_code == 200:
            rows = r.json()
            rows.reverse()  # de desc a cronológico
            return rows
    except Exception:
        pass
    return []


def save_turn(chat_id, role, content):
    if not SUPABASE_URL or not SUPABASE_KEY or not content:
        return
    url = f"{SUPABASE_URL}/rest/v1/{TABLE}"
    try:
        requests.post(
            url,
            headers=_h(),
            json={"chat_id": str(chat_id), "role": role, "content": content},
            timeout=20,
        )
    except Exception:
        pass
HERMES_FILE_EOF

cat > agent.py << 'HERMES_FILE_EOF'
"""El loop de agente real: Claude Opus 4.8 + ejecución de herramientas de verdad.

Este es el pedazo que faltaba en la versión vieja. Aquí:
  1. Mandamos el mensaje + las tools a Claude.
  2. Si Claude pide usar una tool (stop_reason == 'tool_use'), la EJECUTAMOS de verdad.
  3. Le regresamos el resultado real y repetimos.
  4. Terminamos cuando Claude da su respuesta final (stop_reason == 'end_turn').
"""
from anthropic import Anthropic

from config import ANTHROPIC_API_KEY, HERMES_MODEL, MAX_TOKENS, MAX_STEPS
from system_prompt import SYSTEM_PROMPT
from tools import TOOL_SCHEMAS, dispatch
from memory import load_history, save_turn

client = Anthropic(api_key=ANTHROPIC_API_KEY)


def run_agent(chat_id, user_text):
    # Reconstruimos el contexto desde la memoria + el mensaje nuevo.
    history = load_history(chat_id)
    messages = [{"role": h["role"], "content": h["content"]} for h in history]
    messages.append({"role": "user", "content": user_text})

    steps = 0
    final_text = ""

    while True:
        resp = client.messages.create(
            model=HERMES_MODEL,
            max_tokens=MAX_TOKENS,
            system=SYSTEM_PROMPT,
            tools=TOOL_SCHEMAS,
            messages=messages,
        )

        if resp.stop_reason == "tool_use":
            # Guardamos el turno del asistente COMPLETO (preserva thinking + tool_use).
            messages.append({"role": "assistant", "content": resp.content})

            # Ejecutamos cada tool que pidió y juntamos los resultados.
            tool_results = []
            for block in resp.content:
                if block.type == "tool_use":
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

        # Respuesta final: juntamos los bloques de texto.
        final_text = "".join(b.text for b in resp.content if b.type == "text").strip()
        break

    # Persistimos solo el diálogo (no los pasos intermedios).
    save_turn(chat_id, "user", user_text)
    save_turn(chat_id, "assistant", final_text)
    return final_text
HERMES_FILE_EOF

cat > hermes.py << 'HERMES_FILE_EOF'
"""Hermes — entrada principal. Bot de Telegram por long-polling (sin dependencias pesadas).

Seguridad: como Hermes tiene shell + commits + acceso a DB, SOLO responde a los
chat_id en TELEGRAM_ALLOWED_CHAT_IDS. Si la lista está vacía, no trabaja: te dice
tu chat_id para que lo agregues y reinicies.
"""
import time
import traceback

import requests

from config import TELEGRAM_BOT_TOKEN, ALLOWED_CHAT_IDS
from agent import run_agent

TG = f"https://api.telegram.org/bot{TELEGRAM_BOT_TOKEN}"


def send(chat_id, text):
    text = text or "(sin respuesta)"
    # Telegram corta a 4096 chars; partimos en bloques.
    for i in range(0, len(text), 4000):
        try:
            requests.post(
                f"{TG}/sendMessage",
                json={"chat_id": chat_id, "text": text[i:i + 4000]},
                timeout=30,
            )
        except Exception as e:
            print("send error:", e)


def handle(msg):
    chat_id = str(msg["chat"]["id"])
    text = msg.get("text", "")

    # Allowlist vacía -> modo seguro: dile su chat_id y no hagas nada.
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

    send(chat_id, "⚙️ Trabajando...")
    reply = run_agent(chat_id, text)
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

cat > README.md << 'HERMES_FILE_EOF'
# Hermes 🚀

Orquestador (CEO técnico) de la agencia, controlado por **Telegram**, con cerebro
**Claude Opus 4.8** (`claude-opus-4-8`) y **ejecución real de herramientas**.

La diferencia clave con la versión vieja: Hermes ya **no narra, ejecuta**. Cada vez
que dice que hizo algo, es porque corrió una herramienta de verdad y te reporta el
resultado real.

## Qué puede controlar

- **shell** — comandos en el VPS de Hostinger.
- **railway_request** — GraphQL v2 de Railway (deploys, logs, servicios).
- **supabase_query** — leer/escribir tablas en Supabase.
- **github_read_file / github_commit_file / github_list_repos** — el código.
- **http_request** — llamar a tus otros bots por HTTP.

---

## Instalación en el VPS

```bash
# 1. Sube la carpeta hermes/ al VPS y entra
cd hermes

# 2. Entorno virtual + dependencias
python3 -m venv venv
source venv/bin/activate
pip install -r requirements.txt

# 3. Configura las variables
cp .env.example .env
nano .env        # llena tus llaves (ver abajo)
```

### Las llaves que necesitas en `.env`

- `ANTHROPIC_API_KEY` — tu API key de Claude (console.anthropic.com).
- `TELEGRAM_BOT_TOKEN` — de @BotFather (`/newbot`).
- `RAILWAY_API_TOKEN` — Railway → Account Settings → Tokens.
- `SUPABASE_URL` + `SUPABASE_SERVICE_KEY` — Supabase → Project Settings → API.
- `GITHUB_TOKEN` — GitHub → Settings → Developer settings → Personal Access Token (scope `repo`).

### Tabla de memoria en Supabase

Corre esto en el SQL Editor de Supabase:

```sql
create table if not exists hermes_memory (
  id bigint generated always as identity primary key,
  chat_id text not null,
  role text not null,
  content text not null,
  created_at timestamptz not null default now()
);
create index if not exists hermes_memory_chat_idx
  on hermes_memory (chat_id, created_at);
```

---

## Arranque y autorización (paso de seguridad)

La primera vez deja `TELEGRAM_ALLOWED_CHAT_IDS` **vacío**.

```bash
# carga el .env y arranca
export $(grep -v '^#' .env | xargs)
python hermes.py
```

Mándale cualquier mensaje al bot en Telegram. Te va a contestar:
`Tu chat_id es: 123456789`. Copia ese número, pégalo en `.env`:

```
TELEGRAM_ALLOWED_CHAT_IDS=123456789
```

Reinicia. Desde ahí Hermes solo te obedece a ti. **Esto importa**: Hermes tiene
shell y puede commitear código y tocar la DB — no lo dejes abierto a cualquiera.

---

## Dejarlo corriendo siempre (systemd)

Crea `/etc/systemd/system/hermes.service`:

```ini
[Unit]
Description=Hermes Orquestador
After=network.target

[Service]
WorkingDirectory=/root/hermes
EnvironmentFile=/root/hermes/.env
ExecStart=/root/hermes/venv/bin/python /root/hermes/hermes.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now hermes
sudo systemctl status hermes      # ver estado
journalctl -u hermes -f           # ver logs en vivo
```

---

## Cómo extenderlo (agregar una herramienta nueva)

1. Crea `tools/mi_tool.py` con tu función.
2. Agrega su esquema a `TOOL_SCHEMAS` en `tools/__init__.py`.
3. Agrega una línea en `dispatch()` que la llame.

Eso es todo — el loop del agente la usa automáticamente.

## Notas

- Hermes pide confirmación antes de acciones destructivas (rm -rf, borrar tablas,
  force push). Puedes ajustar ese criterio en `system_prompt.py`.
- El modelo se fija en `HERMES_MODEL` (`claude-opus-4-8` por defecto).
- La memoria guarda solo el diálogo, no los pasos intermedios de herramientas.
HERMES_FILE_EOF

cat > .env.example << 'HERMES_FILE_EOF'
# ===== Claude / API =====
ANTHROPIC_API_KEY=sk-ant-...
HERMES_MODEL=claude-opus-4-8
HERMES_MAX_TOKENS=4096
HERMES_MAX_STEPS=12

# ===== Telegram =====
TELEGRAM_BOT_TOKEN=123456:ABC-tu-token-de-BotFather
# Déjalo vacío la primera vez: Hermes te dirá tu chat_id. Luego pégalo aquí.
# Varios separados por coma: 11111111,22222222
TELEGRAM_ALLOWED_CHAT_IDS=

# ===== Railway =====
RAILWAY_API_TOKEN=

# ===== Supabase (service key para acceso completo desde el servidor) =====
SUPABASE_URL=https://ydggvpndcazmyvsdbec.supabase.co
SUPABASE_SERVICE_KEY=

# ===== GitHub (Personal Access Token con scope repo) =====
GITHUB_TOKEN=

# ===== Comportamiento =====
SHELL_TIMEOUT=120
HERMES_HISTORY_LIMIT=40
HERMES_FILE_EOF

cat > tools/__init__.py << 'HERMES_FILE_EOF'
"""Registro de herramientas: los esquemas que ve Claude + el dispatcher que las ejecuta."""
from .shell import run_shell
from .supabase_tool import supabase_query
from .github_tool import gh_read_file, gh_commit_file, gh_list_repos
from .railway_tool import railway_request
from .http_tool import http_request


# Esquemas que se le pasan a la API de Claude (formato tool use).
TOOL_SCHEMAS = [
    {
        "name": "shell",
        "description": (
            "Ejecuta un comando de shell en el VPS de Hostinger. Úsalo para deploys, "
            "git, revisar procesos, archivos, logs locales, instalar paquetes, etc. "
            "Pide confirmación antes de comandos destructivos (rm -rf, matar procesos "
            "de producción, formatear)."
        ),
        "input_schema": {
            "type": "object",
            "properties": {
                "command": {"type": "string", "description": "El comando exacto a ejecutar."}
            },
            "required": ["command"],
        },
    },
    {
        "name": "supabase_query",
        "description": (
            "Lee o escribe en una tabla de Supabase. action puede ser select, insert, "
            "update o delete. update y delete REQUIEREN filters para no afectar toda la tabla."
        ),
        "input_schema": {
            "type": "object",
            "properties": {
                "table": {"type": "string"},
                "action": {"type": "string", "enum": ["select", "insert", "update", "delete"]},
                "filters": {
                    "type": "object",
                    "description": "Pares columna:valor para filtrar (se aplican como igualdad).",
                },
                "data": {
                    "type": "object",
                    "description": "Datos a insertar o actualizar (para insert/update).",
                },
                "columns": {"type": "string", "description": "Columnas a traer en select. Default '*'."},
                "limit": {"type": "integer"},
            },
            "required": ["table", "action"],
        },
    },
    {
        "name": "github_read_file",
        "description": "Lee el contenido de un archivo de un repo de GitHub.",
        "input_schema": {
            "type": "object",
            "properties": {
                "repo": {"type": "string", "description": "Formato 'owner/repo'."},
                "path": {"type": "string", "description": "Ruta del archivo dentro del repo."},
                "ref": {"type": "string", "description": "Branch o commit (opcional)."},
            },
            "required": ["repo", "path"],
        },
    },
    {
        "name": "github_commit_file",
        "description": (
            "Crea o actualiza un archivo en un repo de GitHub (hace un commit). "
            "Si el archivo ya existe, lo actualiza automáticamente."
        ),
        "input_schema": {
            "type": "object",
            "properties": {
                "repo": {"type": "string", "description": "Formato 'owner/repo'."},
                "path": {"type": "string"},
                "content": {"type": "string", "description": "Contenido completo del archivo."},
                "message": {"type": "string", "description": "Mensaje del commit."},
                "branch": {"type": "string", "description": "Branch destino (opcional)."},
            },
            "required": ["repo", "path", "content", "message"],
        },
    },
    {
        "name": "github_list_repos",
        "description": "Lista los repos del usuario, o de una organización si pasas 'org'.",
        "input_schema": {
            "type": "object",
            "properties": {
                "org": {"type": "string", "description": "Nombre de la organización (opcional)."}
            },
        },
    },
    {
        "name": "railway_request",
        "description": (
            "Hace una petición GraphQL v2 a Railway (deploys, logs, servicios, variables). "
            "Endpoint: https://backboard.railway.app/graphql/v2. Construye la query GraphQL "
            "y sus variables. Si un campo no existe, Railway devuelve el error para corregir."
        ),
        "input_schema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "La query o mutation GraphQL."},
                "variables": {"type": "object", "description": "Variables de la query (opcional)."},
            },
            "required": ["query"],
        },
    },
    {
        "name": "http_request",
        "description": "Hace una petición HTTP a cualquier URL. Úsalo para hablarle a tus otros bots.",
        "input_schema": {
            "type": "object",
            "properties": {
                "method": {"type": "string", "description": "GET, POST, PUT, DELETE, etc."},
                "url": {"type": "string"},
                "headers": {"type": "object"},
                "json_body": {"type": "object", "description": "Cuerpo JSON (para POST/PUT)."},
                "params": {"type": "object", "description": "Query params."},
            },
            "required": ["method", "url"],
        },
    },
]


def dispatch(name, inp):
    """Ejecuta de verdad la herramienta que pidió Claude y devuelve un string con el resultado."""
    inp = inp or {}
    try:
        if name == "shell":
            return run_shell(inp["command"])
        if name == "supabase_query":
            return supabase_query(
                inp["table"], inp["action"],
                inp.get("filters"), inp.get("data"),
                inp.get("columns", "*"), inp.get("limit"),
            )
        if name == "github_read_file":
            return gh_read_file(inp["repo"], inp["path"], inp.get("ref"))
        if name == "github_commit_file":
            return gh_commit_file(inp["repo"], inp["path"], inp["content"], inp["message"], inp.get("branch"))
        if name == "github_list_repos":
            return gh_list_repos(inp.get("org"))
        if name == "railway_request":
            return railway_request(inp["query"], inp.get("variables"))
        if name == "http_request":
            return http_request(inp["method"], inp["url"], inp.get("headers"), inp.get("json_body"), inp.get("params"))
        return f"ERROR: herramienta desconocida '{name}'."
    except KeyError as e:
        return f"ERROR: falta el parámetro requerido {e} para la herramienta '{name}'."
    except Exception as e:
        return f"ERROR ejecutando '{name}': {e}"
HERMES_FILE_EOF

cat > tools/shell.py << 'HERMES_FILE_EOF'
"""Ejecuta comandos en el VPS. Con timeout y captura de stdout/stderr."""
import subprocess

from config import SHELL_TIMEOUT


def run_shell(command: str) -> str:
    try:
        p = subprocess.run(
            command,
            shell=True,
            capture_output=True,
            text=True,
            timeout=SHELL_TIMEOUT,
        )
        out = (p.stdout or "")[-6000:]
        err = (p.stderr or "")[-2000:]
        return f"exit_code={p.returncode}\n--- STDOUT ---\n{out}\n--- STDERR ---\n{err}"
    except subprocess.TimeoutExpired:
        return f"ERROR: el comando excedió el timeout de {SHELL_TIMEOUT}s y fue cancelado."
    except Exception as e:
        return f"ERROR ejecutando shell: {e}"
HERMES_FILE_EOF

cat > tools/supabase_tool.py << 'HERMES_FILE_EOF'
"""Acceso a Supabase via PostgREST (REST). Sin dependencias extra."""
import json

import requests

from config import SUPABASE_URL, SUPABASE_KEY


def _headers():
    return {
        "apikey": SUPABASE_KEY,
        "Authorization": f"Bearer {SUPABASE_KEY}",
        "Content-Type": "application/json",
    }


def supabase_query(table, action, filters=None, data=None, columns="*", limit=None):
    if not SUPABASE_URL or not SUPABASE_KEY:
        return "ERROR: SUPABASE_URL o SUPABASE_SERVICE_KEY no están configurados."

    url = f"{SUPABASE_URL}/rest/v1/{table}"
    headers = _headers()
    params = {}
    filters = filters or {}

    try:
        if action == "select":
            params["select"] = columns
            for k, v in filters.items():
                params[k] = f"eq.{v}"
            if limit:
                params["limit"] = limit
            r = requests.get(url, headers=headers, params=params, timeout=30)

        elif action == "insert":
            headers["Prefer"] = "return=representation"
            r = requests.post(url, headers=headers, json=data, timeout=30)

        elif action == "update":
            headers["Prefer"] = "return=representation"
            for k, v in filters.items():
                params[k] = f"eq.{v}"
            if not params:
                return "ERROR: update requiere 'filters' para no afectar toda la tabla."
            r = requests.patch(url, headers=headers, params=params, json=data, timeout=30)

        elif action == "delete":
            for k, v in filters.items():
                params[k] = f"eq.{v}"
            if not params:
                return "ERROR: delete requiere 'filters' para no vaciar toda la tabla."
            headers["Prefer"] = "return=representation"
            r = requests.delete(url, headers=headers, params=params, timeout=30)

        else:
            return f"ERROR: action desconocida '{action}'. Usa select/insert/update/delete."

        try:
            return f"status={r.status_code}\n{json.dumps(r.json())[:6000]}"
        except Exception:
            return f"status={r.status_code}\n{r.text[:2000]}"

    except Exception as e:
        return f"ERROR en supabase_query: {e}"
HERMES_FILE_EOF

cat > tools/github_tool.py << 'HERMES_FILE_EOF'
"""GitHub via REST API (api.github.com). Endpoints estables."""
import base64
import json

import requests

from config import GITHUB_TOKEN

API = "https://api.github.com"


def _h():
    return {
        "Authorization": f"Bearer {GITHUB_TOKEN}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    }


def gh_read_file(repo, path, ref=None):
    """repo en formato 'owner/repo'. Devuelve el contenido del archivo."""
    if not GITHUB_TOKEN:
        return "ERROR: GITHUB_TOKEN no configurado."
    url = f"{API}/repos/{repo}/contents/{path}"
    params = {"ref": ref} if ref else {}
    try:
        r = requests.get(url, headers=_h(), params=params, timeout=30)
        if r.status_code != 200:
            return f"status={r.status_code} {r.text[:500]}"
        j = r.json()
        content = base64.b64decode(j["content"]).decode("utf-8", "replace")
        return content[:8000]
    except Exception as e:
        return f"ERROR gh_read_file: {e}"


def gh_commit_file(repo, path, content, message, branch=None):
    """Crea o actualiza un archivo (un commit). repo = 'owner/repo'."""
    if not GITHUB_TOKEN:
        return "ERROR: GITHUB_TOKEN no configurado."
    url = f"{API}/repos/{repo}/contents/{path}"
    try:
        # Si el archivo ya existe, necesitamos su sha para actualizarlo.
        params = {"ref": branch} if branch else {}
        g = requests.get(url, headers=_h(), params=params, timeout=30)
        sha = g.json().get("sha") if g.status_code == 200 else None

        body = {
            "message": message,
            "content": base64.b64encode(content.encode("utf-8")).decode("ascii"),
        }
        if branch:
            body["branch"] = branch
        if sha:
            body["sha"] = sha

        r = requests.put(url, headers=_h(), json=body, timeout=30)
        return f"status={r.status_code} {r.text[:600]}"
    except Exception as e:
        return f"ERROR gh_commit_file: {e}"


def gh_list_repos(org=None):
    """Lista repos del usuario autenticado, o de una organización si se pasa 'org'."""
    if not GITHUB_TOKEN:
        return "ERROR: GITHUB_TOKEN no configurado."
    url = f"{API}/orgs/{org}/repos" if org else f"{API}/user/repos"
    try:
        r = requests.get(url, headers=_h(), params={"per_page": 100, "sort": "updated"}, timeout=30)
        if r.status_code != 200:
            return f"status={r.status_code} {r.text[:500]}"
        return json.dumps([x["full_name"] for x in r.json()])
    except Exception as e:
        return f"ERROR gh_list_repos: {e}"
HERMES_FILE_EOF

cat > tools/railway_tool.py << 'HERMES_FILE_EOF'
"""Cliente GraphQL v2 de Railway.

El transporte (POST con {query, variables} y Authorization Bearer) es estándar y
estable. Los nombres exactos de campos del schema de Railway pueden cambiar; Hermes
construye la query y, si un campo no existe, Railway responde con el error exacto
para corregir. Endpoint público: https://backboard.railway.app/graphql/v2
"""
import requests

from config import RAILWAY_API_TOKEN

ENDPOINT = "https://backboard.railway.app/graphql/v2"


def railway_request(query, variables=None):
    if not RAILWAY_API_TOKEN:
        return "ERROR: RAILWAY_API_TOKEN no configurado."
    headers = {
        "Authorization": f"Bearer {RAILWAY_API_TOKEN}",
        "Content-Type": "application/json",
    }
    try:
        r = requests.post(
            ENDPOINT,
            headers=headers,
            json={"query": query, "variables": variables or {}},
            timeout=30,
        )
        return f"status={r.status_code}\n{r.text[:6000]}"
    except Exception as e:
        return f"ERROR railway_request: {e}"
HERMES_FILE_EOF

cat > tools/http_tool.py << 'HERMES_FILE_EOF'
"""Cliente HTTP genérico: para hablarle a tus otros bots (webhooks/endpoints)."""
import requests


def http_request(method, url, headers=None, json_body=None, params=None):
    try:
        r = requests.request(
            method.upper(),
            url,
            headers=headers or {},
            json=json_body,
            params=params,
            timeout=30,
        )
        return f"status={r.status_code}\n{r.text[:6000]}"
    except Exception as e:
        return f"ERROR http_request: {e}"
HERMES_FILE_EOF

echo ""
echo "Creando virtualenv..."
python3 -m venv venv
echo "Instalando dependencias..."
./venv/bin/pip install -q -r requirements.txt
echo ""
echo "=== Hermes instalado en /root/hermes ==="
ls -la /root/hermes
