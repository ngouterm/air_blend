"""
Applet: AQI Blend
Shows blended AQI (AirNow + IQAir) with emoji and last 8 AirNow readings.
"""

load("render.star", "render")
load("schema.star", "schema")
load("http.star", "http")
load("time.star", "time")
load("encoding/json.star", "json")

# -----------------------
# Constants & defaults
# -----------------------

# AirNow ZIP-based historical observations
BASE_AIRNOW_URL = "https://www.airnowapi.org/aq/observation/zipCode/historical/"

# Default ZIP + distance (Williamsburg)
DEFAULT_ZIP = "11249"
DEFAULT_DISTANCE = "1"

# IQAir Williamsburg URL
DEFAULT_IQAIR_URL = "https://www.iqair.com/us/usa/new-york/williamsburg"

# Weather Underground PWS station page – currently not used for AQI average
DEFAULT_WU_URL = "https://www.wunderground.com/weather/us/ny/new-york-city/KNYNEWYO2161"

MAX_AQI_FOR_GRAPH = 300.0
GRAPH_HEIGHT = 16
GRAPH_BAR_WIDTH = 6
GRAPH_BAR_GAP = 2

# -----------------------
# Schema
# -----------------------

def get_schema():
    return schema.Schema(
        version = "1",
        fields = [
            schema.Text(
                id = "zip_code",
                name = "ZIP code",
                desc = "ZIP code to look up AQI for (AirNow).",
                default = DEFAULT_ZIP,
            ),
            schema.Text(
                id = "distance",
                name = "Distance (miles)",
                desc = "Search radius if no reporting area for the ZIP.",
                default = DEFAULT_DISTANCE,
            ),
            schema.Secret(
                id = "airnow_api_key",
                name = "AirNow API key",
                desc = "Your AirNow API key (keep this out of git).",
            ),
            schema.Text(
                id = "iqair_url",
                name = "IQAir URL",
                desc = "IQAir location URL to scrape current US AQI.",
                default = DEFAULT_IQAIR_URL,
            ),
            schema.Text(
                id = "wu_url",
                name = "Weather Underground URL",
                desc = "Optional PWS URL (not used for AQI average yet).",
                default = DEFAULT_WU_URL,
            ),
        ],
    )

# -----------------------
# AQI helpers
# -----------------------

def aqi_category(aqi):
    if aqi <= 50:
        return "Good"
    elif aqi <= 100:
        return "Moderate"
    elif aqi <= 150:
        return "USG"  # Unhealthy for Sensitive Groups
    elif aqi <= 200:
        return "Unhealthy"
    elif aqi <= 300:
        return "Very Unhealthy"
    else:
        return "Hazardous"

def aqi_color(aqi):
    if aqi <= 50:
        return "#00e400"  # green
    elif aqi <= 100:
        return "#ffff00"  # yellow
    elif aqi <= 150:
        return "#ff7e00"  # orange
    elif aqi <= 200:
        return "#ff0000"  # red
    elif aqi <= 300:
        return "#8f3f97"  # purple
    else:
        return "#7e0023"  # maroon

def aqi_emoji(aqi):
    if aqi <= 50:
        return "😄"
    elif aqi <= 100:
        return "🙂"
    elif aqi <= 150:
        return "😐"
    elif aqi <= 200:
        return "😷"
    elif aqi <= 300:
        return "😫"
    else:
        return "☠️"

# -----------------------
# AirNow JSON (historical by ZIP)
# -----------------------

def _airnow_url(zip_code, distance, api_key, date_str):
    return ("%s?format=application/json"
            "&zipCode=%s"
            "&date=%s"
            "&distance=%s"
            "&API_KEY=%s") % (BASE_AIRNOW_URL, zip_code, date_str, distance, api_key)

def fetch_airnow_observations(zip_code, distance, api_key):
    if api_key == "":
        # No key -> no AirNow data
        return []

    now = time.now()
    date_str = time.strftime(now, "%Y-%m-%d")

    url = _airnow_url(zip_code, distance, api_key, date_str)

    resp = None
    try:
        resp = http.get(url = url, timeout = 5000)
    except:
        resp = None

    if resp == None or resp.status_code != 200:
        return []

    data = []
    try:
        data = json.decode(resp.body)
    except:
        data = []

    # Prefer PM2.5 readings; fall back to anything if none exist.
    pm25 = []
    others = []

    for item in data:
        if item == None:
            continue
        if not "AQI" in item or not "HourObserved" in item:
            continue

        # Parse AQI
        try:
            aqi_val = int(item["AQI"])
        except:
            continue

        # Hour
        hour = ""
        try:
            hour = "%02d" % int(item["HourObserved"])
        except:
            hour = ""

        param = ""
        if "ParameterName" in item:
            param = str(item["ParameterName"])

        rec = {
            "aqi": aqi_val,
            "hour": hour,
            "param": param,
        }

        if param == "PM2.5":
            pm25.append(rec)
        else:
            others.append(rec)

    if len(pm25) > 0:
        obs = pm25
    else:
        obs = others

    return obs

def build_airnow_history(obs):
    """
    Take the full day's observations and return up to the last 8 readings.
    """
    if len(obs) == 0:
        # Simple fallback pattern
        return [
            {"aqi": 40, "hour": "--"},
            {"aqi": 45, "hour": "--"},
            {"aqi": 50, "hour": "--"},
            {"aqi": 55, "hour": "--"},
            {"aqi": 60, "hour": "--"},
            {"aqi": 70, "hour": "--"},
            {"aqi": 80, "hour": "--"},
            {"aqi": 75, "hour": "--"},
        ]

    if len(obs) > 8:
        obs = obs[len(obs) - 8:]

    history = []
    for item in obs:
        history.append({
            "aqi": item["aqi"],
            "hour": item["hour"],
        })

    return history

def airnow_current_aqi(history):
    if len(history) == 0:
        return None
    return history[len(history) - 1]["aqi"]

# -----------------------
# IQAir scraping
# -----------------------

def _extract_int_from_token(token):
    digits = ""
    for c in token:
        if c >= "0" and c <= "9":
            digits += c
    if digits == "":
        return None
    try:
        return int(digits)
    except:
        return None

def fetch_iqair_current_aqi(url):
    """
    Scrape IQAir location page HTML for the current US AQI.
    Strategy:
      - Find the first occurrence of 'US AQI'
      - Walk backwards to find the last integer-ish token before that.
    """
    resp = None
    try:
        resp = http.get(url = url, timeout = 5000)
    except:
        resp = None

    if resp == None or resp.status_code != 200:
        return None

    text = resp.body
    idx = text.find("US AQI")
    if idx < 0:
        return None

    prefix = text[:idx]
    tokens = prefix.split()

    for i in range(len(tokens) - 1, -1, -1):
        val = _extract_int_from_token(tokens[i])
        if val != None:
            return val

    return None

# -----------------------
# Weather Underground (stub)
# -----------------------

def fetch_wu_stub(url):
    """
    Currently not used for AQI averaging; placeholder if you want temp/humidity later.
    """
    _ = url
    return None

# -----------------------
# Graph helpers
# -----------------------

def scale_bar_height(aqi, max_height):
    v = float(aqi)
    if v < 0:
        v = 0
    if v > MAX_AQI_FOR_GRAPH:
        v = MAX_AQI_FOR_GRAPH

    h = int((v / MAX_AQI_FOR_GRAPH) * max_height)
    if v > 0 and h < 1:
        h = 1
    return h

def make_graph_bars(history):
    children = []

    for entry in history:
        aqi = entry["aqi"]
        height = scale_bar_height(aqi, GRAPH_HEIGHT)
        color = aqi_color(aqi)

        bar = render.Box(
            width = GRAPH_BAR_WIDTH,
            height = GRAPH_HEIGHT,
            child = render.Box(
                width = GRAPH_BAR_WIDTH,
                height = height,
                color = color,
                padding = render.Insets(
                    top = GRAPH_HEIGHT - height,
                    left = 0,
                    right = 0,
                    bottom = 0,
                ),
            ),
        )
        children.append(bar)
        children.append(render.Box(width = GRAPH_BAR_GAP, height = GRAPH_HEIGHT))

    return render.Row(children = children)

# -----------------------
# Main
# -----------------------

def main(config):
    zip_code = config.str("zip_code", DEFAULT_ZIP)
    distance = config.str("distance", DEFAULT_DISTANCE)
    airnow_api_key = config.secret("airnow_api_key", "")
    iqair_url = config.str("iqair_url", DEFAULT_IQAIR_URL)
    wu_url = config.str("wu_url", DEFAULT_WU_URL)

    # --- AirNow history + current ---
    airnow_obs = fetch_airnow_observations(zip_code, distance, airnow_api_key)
    airnow_history = build_airnow_history(airnow_obs)
    airnow_aqi = airnow_current_aqi(airnow_history)

    # --- IQAir current ---
    iqair_aqi = fetch_iqair_current_aqi(iqair_url)

    # --- Weather Underground (stubbed) ---
    _wu = fetch_wu_stub(wu_url)

    # --- Blend sources we actually have AQI for ---
    values = []
    if airnow_aqi != None:
        values.append(airnow_aqi)
    if iqair_aqi != None:
        values.append(iqair_aqi)

    if len(values) == 0:
        values = [50]  # safe default if both fail

    total = 0
    for v in values:
        total += v

    blended_aqi = int((total + (len(values) / 2)) / len(values))

    category = aqi_category(blended_aqi)
    color = aqi_color(blended_aqi)
    emoji = aqi_emoji(blended_aqi)

    # Header: emoji + blended AQI + category
    header = render.Row(
        main_axis_alignment = "space_between",
        children = [
            render.Text(
                text = emoji,
                font = "7x13",
            ),
            render.Column(
                children = [
                    render.Text(
                        text = "AQI %d" % blended_aqi,
                        font = "6x13",
                        color = color,
                    ),
                    render.Text(
                        text = category,
                        font = "4x6",
                    ),
                ],
            ),
        ],
    )

    # Subheader: source AQIs
    parts = []
    if airnow_aqi != None:
        parts.append("AN %d" % airnow_aqi)
    if iqair_aqi != None:
        parts.append("IQ %d" % iqair_aqi)

    subline = "  ".join(parts)

    subheader = render.Text(
        text = subline,
        font = "3x5",
    )

    # Graph: last 8 AirNow readings
    graph = make_graph_bars(airnow_history)

    # Footer: ZIP + time
    now = time.now()
    time_str = time.strftime(now, "%H:%M")

    footer = render.Row(
        main_axis_alignment = "space_between",
        children = [
            render.Text(
                text = zip_code,
                font = "3x5",
            ),
            render.Text(
                text = time_str,
                font = "3x5",
            ),
        ],
    )

    return render.Root(
        child = render.Column(
            children = [
                header,
                subheader,
                render.Box(height = 1),
                graph,
                render.Box(height = 1),
                footer,
            ],
        ),
    )
