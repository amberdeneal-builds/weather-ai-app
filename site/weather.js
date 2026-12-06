/* Weather AI — the front end of the real service.
 *
 * Plain ES5-ish JavaScript, no framework and no build step, same as the
 * résumé page next door. The interesting decisions are the unit conversions
 * (the API answers in SI, the audience is American), the three distinct
 * failure states, and surfacing which cloud served the summary.
 */

(function () {
  "use strict";

  // The weather route is "ANY /" on the HTTP API - the root path, NOT
  // "/weather". The API's only other route is "GET /visits" for the resume
  // counter. Pointing at /weather 404s every request, and API Gateway's own
  // 404 carries no Access-Control-Allow-Origin header, so the browser reports
  // a generic "Failed to fetch" that looks exactly like a CORS misconfiguration.
  // That cost an evening; hence this comment.
  var ENDPOINT = "https://api.amberdeneal.dev/";

  // Hardcoded rather than geocoded. A geocoder would mean a third-party API,
  // another CORS surface and another thing to rate-limit, to turn a typed city
  // name into two numbers. The National Weather Service is US-only anyway, so
  // the useful set is small and finite. "Use my location" covers everywhere
  // else in the country without asking anyone to type coordinates.
  var CITIES = [
    { name: "Silver Spring, MD", lat: 38.9907, lon: -77.0261 },
    { name: "Washington, DC", lat: 38.9072, lon: -77.0369 },
    { name: "New York, NY", lat: 40.7128, lon: -74.006 },
    { name: "Chicago, IL", lat: 41.8781, lon: -87.6298 },
    { name: "Denver, CO", lat: 39.7392, lon: -104.9903 },
    { name: "Seattle, WA", lat: 47.6062, lon: -122.3321 },
    { name: "Miami, FL", lat: 25.7617, lon: -80.1918 },
    { name: "Los Angeles, CA", lat: 34.0522, lon: -118.2437 }
  ];

  var el = {
    cities: document.getElementById("cities"),
    locate: document.getElementById("locate"),
    result: document.getElementById("result"),
    resultCity: document.getElementById("resultCity"),
    readings: document.getElementById("readings"),
    provider: document.getElementById("provider"),
    insightText: document.getElementById("insightText"),
    meta: document.getElementById("meta"),
    status: document.getElementById("status")
  };

  // ---- units -------------------------------------------------------------
  // The API returns exactly what the NWS station reported: Celsius, km/h,
  // Pascals. Converting in the browser rather than in the Lambda keeps the API
  // honest about its source and leaves the presentation decision here, where
  // it belongs.

  function cToF(c) { return (c * 9) / 5 + 32; }
  function kmhToMph(k) { return k * 0.621371; }
  function paToInHg(pa) { return pa / 3386.389; }

  function round(n, places) {
    var f = Math.pow(10, places || 0);
    return Math.round(n * f) / f;
  }

  // Every NWS field can legitimately be null — stations routinely lack a
  // sensor. A dash is the honest rendering; "0" would be a lie.
  function has(v) { return v !== null && v !== undefined && !isNaN(v); }

  function reading(label, value, sub) {
    var d = document.createElement("div");
    d.className = "reading";
    var l = document.createElement("span");
    l.className = "reading-label";
    l.textContent = label;
    var v = document.createElement("span");
    v.className = "reading-value";
    v.textContent = value;
    d.appendChild(l);
    d.appendChild(v);
    if (sub) {
      var s = document.createElement("span");
      s.className = "reading-sub";
      s.textContent = sub;
      d.appendChild(s);
    }
    return d;
  }

  function renderReadings(c) {
    el.readings.textContent = "";

    el.readings.appendChild(
      has(c.temperature_c)
        ? reading("Temperature", round(cToF(c.temperature_c)) + "°F", round(c.temperature_c, 1) + "°C")
        : reading("Temperature", "—", "not reported")
    );

    el.readings.appendChild(
      has(c.relative_humidity_pct)
        ? reading("Humidity", round(c.relative_humidity_pct) + "%")
        : reading("Humidity", "—", "not reported")
    );

    el.readings.appendChild(
      has(c.wind_speed_kmh)
        ? reading("Wind", round(kmhToMph(c.wind_speed_kmh)) + " mph", round(c.wind_speed_kmh, 1) + " km/h")
        : reading("Wind", "—", "not reported")
    );

    el.readings.appendChild(
      has(c.barometric_pressure_pa)
        ? reading(
            "Pressure",
            round(paToInHg(c.barometric_pressure_pa), 2) + " inHg",
            round(c.barometric_pressure_pa / 100) + " hPa"
          )
        : reading("Pressure", "—", "not reported")
    );

    if (c.text_description) {
      el.readings.appendChild(reading("Conditions", c.text_description));
    }
    if (c.forecast_short) {
      el.readings.appendChild(reading("Today", c.forecast_short));
    }
  }

  function renderProvider(provider) {
    var map = {
      bedrock: { cls: "bedrock", text: "Amazon Bedrock" },
      vertex: { cls: "vertex", text: "Google Vertex AI — failover" },
      unknown: { cls: "unknown", text: "provider not recorded" }
    };
    var p = map[provider] || map.unknown;
    el.provider.className = "badge " + p.cls;
    el.provider.textContent = p.text;
    el.provider.title =
      provider === "vertex"
        ? "Bedrock was unavailable, so this summary came from Google Vertex AI in a different cloud. The Lambda authenticated with its own AWS role through Workload Identity Federation."
        : provider === "bedrock"
        ? "Served by the primary provider."
        : "This response came from a cache entry written before the provider was recorded.";
  }

  function setStatus(kind, message) {
    el.status.className = "status" + (kind ? " " + kind : "");
    el.status.textContent = "";
    var p = document.createElement("p");
    p.textContent = message;
    el.status.appendChild(p);
    el.status.hidden = false;
  }

  function markSelected(name) {
    var buttons = el.cities.querySelectorAll("button");
    for (var i = 0; i < buttons.length; i++) {
      buttons[i].setAttribute("aria-pressed", buttons[i].dataset.name === name ? "true" : "false");
    }
  }

  function load(lat, lon, label) {
    setStatus("loading", "Fetching live conditions");
    el.result.hidden = true;

    var url = ENDPOINT + "?lat=" + encodeURIComponent(lat) + "&lon=" + encodeURIComponent(lon);
    if (label) url += "&city=" + encodeURIComponent(label);

    fetch(url, { method: "GET", cache: "no-store" })
      .then(function (res) {
        // Read the body either way: a 502 from this API carries a useful
        // message in the same JSON shape as a success, and throwing on
        // !res.ok would discard it.
        return res.json().then(function (body) {
          return { ok: res.ok, status: res.status, body: body };
        });
      })
      .then(function (r) {
        if (!r.ok) {
          // 502 is the designed degradation: NWS unreachable, or BOTH AI
          // providers down. Worth naming rather than showing "error".
          if (r.status === 502) {
            setStatus(
              "warn",
              "Upstream failure: " +
                (r.body && r.body.error ? r.body.error : "no detail") +
                " — this is the API reporting that the National Weather Service, or both AI providers, could not be reached."
            );
          } else if (r.status === 400) {
            setStatus("error", "Bad request: " + (r.body && r.body.error ? r.body.error : "check the coordinates."));
          } else {
            setStatus("error", "HTTP " + r.status + " from the API.");
          }
          return;
        }

        var d = r.body;
        el.resultCity.textContent = d.city || label || lat + ", " + lon;
        renderReadings(d.conditions || {});
        renderProvider(d.ai_provider);
        el.insightText.textContent = d.ai_insight || "";

        var when = d.checked_at ? new Date(d.checked_at * 1000) : null;
        el.meta.textContent =
          (d.from_cache ? "From cache — no model invocation" : "Fresh — fetched and summarised just now") +
          (when ? " · observed " + when.toLocaleTimeString() : "") +
          (d.conditions && d.conditions.station ? " · station " + d.conditions.station : "");

        el.result.hidden = false;
        el.status.hidden = true;
      })
      .catch(function (err) {
        // A CORS rejection and a dead network are indistinguishable from here:
        // the browser refuses to tell JavaScript why, deliberately. Both show
        // the same message, which names the likely cause rather than pretending
        // to know.
        setStatus(
          "error",
          "Could not reach the API (" +
            err.message +
            "). Either the network is down, or the response was blocked because its " +
            "Access-Control-Allow-Origin header does not match this page's origin."
        );
      });
  }

  // ---- wiring ------------------------------------------------------------

  CITIES.forEach(function (c) {
    var b = document.createElement("button");
    b.type = "button";
    b.textContent = c.name;
    b.dataset.name = c.name;
    b.setAttribute("aria-pressed", "false");
    b.addEventListener("click", function () {
      markSelected(c.name);
      load(c.lat, c.lon, c.name);
    });
    el.cities.appendChild(b);
  });

  el.locate.addEventListener("click", function () {
    if (!navigator.geolocation) {
      setStatus("error", "This browser does not expose a location API.");
      return;
    }
    setStatus("loading", "Asking the browser for your location");
    navigator.geolocation.getCurrentPosition(
      function (pos) {
        markSelected(null);
        // Four decimals is about 11 metres, far more than enough, and the API
        // rounds to two for its cache key anyway.
        load(round(pos.coords.latitude, 4), round(pos.coords.longitude, 4), "My location");
      },
      function (e) {
        setStatus("error", "Location unavailable: " + e.message + ". Pick a city instead.");
      },
      { timeout: 10000, maximumAge: 300000 }
    );
  });

  // Load something on arrival rather than showing an empty page. Silver Spring
  // because that is where this was built.
  markSelected(CITIES[0].name);
  load(CITIES[0].lat, CITIES[0].lon, CITIES[0].name);
})();
