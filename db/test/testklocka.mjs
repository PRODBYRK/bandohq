/* Testklocka: samma klockslag, men dagens datum satt till TEST_DATE (ÅÅÅÅ-MM-DD).
   db.test.mjs är skriven mot kalendern runt 2026-11-26 (pass "i framtiden", veckodagar i
   mejltexter, årskvoter). Utan klockan ruttnar den när datumen passeras. PGlite läser
   tiden via Date, så now() och current_date i databasen följer med.
   Körs med: TEST_DATE=2026-11-26 node --import ./testklocka.mjs db.test.mjs (test/run.py gör det). */
const want = process.env.TEST_DATE;
if (want) {
  const Real = Date, realNow = Real.now.bind(Real);
  const today = new Real(realNow()); today.setHours(0, 0, 0, 0);
  const target = new Real(want + 'T00:00:00'); 
  const OFF = target.getTime() - today.getTime();
  class FakeDate extends Real {
    constructor(...a) { if (a.length === 0) super(realNow() + OFF); else super(...a); }
    static now() { return realNow() + OFF; }
  }
  globalThis.Date = FakeDate;
}
