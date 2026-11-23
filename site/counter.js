/* Cloud Resume Challenge, Step 3 — the front end of the visitor counter.
 *
 * One GET, one number on the page. The interesting decisions are the two
 * failure behaviours and the one honest compromise, all noted below.
 */

(function () {
  "use strict";

  // Set this to the deployed endpoint. terraform output resume_counter_url
  // prints it after apply.
  var ENDPOINT = "https://api.amberdeneal.dev/visits";

  var el = document.getElementById("visit-count");
  if (!el) return;

  // A GET that increments a counter is not strictly correct REST — GET is
  // meant to be side-effect free. It's the standard Cloud Resume Challenge
  // shape, and it buys something real: a plain GET with no custom headers
  // needs no CORS preflight, so there's no OPTIONS route to add to an API
  // Gateway that's shared with the weather API. Worth knowing it's a
  // compromise rather than discovering it in an interview.
  fetch(ENDPOINT, { method: "GET", cache: "no-store" })
    .then(function (res) {
      if (!res.ok) throw new Error("counter returned " + res.status);
      return res.json();
    })
    .then(function (data) {
      var n = Number(data && data.visits);
      if (!Number.isFinite(n)) throw new Error("no usable count in response");

      el.textContent = n.toLocaleString() + (n === 1 ? " visit" : " visits");
      el.hidden = false;
    })
    .catch(function (err) {
      // Stay hidden. A resume that shows "0 visits" or "error loading
      // counter" looks worse than one that shows nothing at all, and the
      // counter is the least important thing on the page.
      console.warn("visit counter unavailable:", err.message);
    });
})();
