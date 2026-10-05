//+------------------------------------------------------------------+
//| ZeroMQ_Bridge.mq4                                                |
//| Unified ZeroMQ bridge — replaces ClaudeDataExport + MCP_Ultimate|
//|                                                                   |
//| INSTALLATION (one-time manual steps):                            |
//|   1. Download mql-zmq: https://github.com/dingmaotu/mql-zmq      |
//|   2. Copy libzmq.dll → <MT4_DATA>\MQL4\Libraries\libzmq.dll      |
//|   3. Copy Zmq\ folder → <MT4_DATA>\MQL4\Include\Zmq\            |
//|   4. MT4 → Tools → Options → Expert Advisors → Allow DLL imports |
//|   5. Compile this EA in MetaEditor (F7)                          |
//|   6. Attach to any chart (it runs for all configured symbols)    |
//|                                                                   |
//| Socket topology (MT4 binds, Python connects):                    |
//|   PUSH tcp://*:5556  → Python PULL  (indicator data, ~1s push)  |
//|   REP  tcp://*:5555  ← Python REQ   (orders / close / modify)   |
//|                                                                   |
//| JSON values are strings to match existing file-format parsing.   |
//| Keys are identical to claude_data_SYMBOL.txt / positions.txt so  |
//| agent.py requires zero changes.                                   |
//+------------------------------------------------------------------+
#property copyright "Claude Trading Agent"
#property version   "1.00"
#property strict

#include <Zmq/Zmq.mqh>

// ---------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------
extern int    UpdateIntervalSec = 3;          // Data push interval (seconds)
extern int    DataPushPort      = 5558;       // PUSH port (data → Python) — scalper
extern int    OrderRepPort      = 5557;       // REP port  (orders ← Python) — scalper
// SymbolList is loaded from MQL4\Files\symbols.txt at OnInit if the file is
// present (deploy_ea.bat copies it from D:\Claude - MT4 - Scalper\symbols.txt).
// This default is the fallback used when symbols.txt is missing — keep it in
// sync with the scalper repo's symbols.txt so a manual reattach still works.
extern string SymbolList        = "EURUSD.r,GBPUSD.r,USDJPY.r,NZDUSD.r,CADJPY.r,AUDUSD.r,USDCHF.r,GBPAUD.r,GBPJPY.r,XAUUSD.r";
extern int    MagicNumber       = 20260200;   // scalper magic (swing uses 20260101)
extern string SymbolListFile    = "symbols.txt";   // file under MQL4\Files\ — blank to disable runtime load
// EnablePush=false makes this a REP-only bridge (history/orders), skipping all
// PUSH sends. A ZMQ PUSH socket with no connected consumer BLOCKS on send (mute
// state), which hangs OnTimer before the REP drain and kills REP. The file-based
// swing agent never consumes the PUSH stream, so it runs this bridge with
// EnablePush=false (history side-channel only). Leave true for the scalper and
// for a future direct-ZMQ agent that PULLs the data stream.
extern bool   EnablePush        = true;       // false = REP-only (no data PUSH)

// ---------------------------------------------------------------------------
// DEAD-MAN HEARTBEAT (2026-09-06)
// ---------------------------------------------------------------------------
// THE GAP IT CLOSES. Python cannot flatten over a failed bridge, so every
// agent-side protection -- the time exit, the 16:30 flatten, the profit lock --
// is unavailable exactly when the CHANNEL is the thing that broke. Only a
// broker-side contract can act then. Server-side SL/TP still bound the loss,
// which is why this was filed as a gap and not an emergency.
//
// WHAT IT DOES, and it is deliberately the NARROW half: on expiry the bridge
// REFUSES NEW ORDERS. It does not flatten. Flattening on a heartbeat expiry
// would close live positions on a transient socket hiccup, turning a
// communications fault into a realised loss -- worse than the disease. Refusing
// an entry is fail-safe: the cost is a skipped trade.
//
// THE REAL SCENARIO IT GUARDS. ZMQ REQ/REP queues. An order computed on a quote
// from minutes ago can sit in a socket buffer and be delivered late, after a
// reconnect -- and the agent's own staleness and drift aborts all run BEFORE the
// send, so they cannot see it. A stale heartbeat is the only evidence available
// on this side that the message crossing the wire is older than it looks.
//
// SELF-ARMING, which is what makes it safe to ship enabled. g_hbArmed starts
// false and is set by the FIRST ping. A consumer that never pings is never armed
// and is never refused, so the file-based swing bridge (magic 20260101,
// EnablePush=false, no pings) is untouched BY CONSTRUCTION rather than by a
// setting someone has to remember on every reattach. HeartbeatTimeoutSec=0
// disables it outright.
//
// CLOSE and MODIFY are NEVER gated -- reducing or protecting an existing
// position must work even when the channel is suspect. Only NEW exposure is
// refused.
extern int    HeartbeatTimeoutSec = 90;       // 0 = off; refuse NEW orders after this many seconds with no ping

uint     g_lastHeartbeatMs = 0;               // GetTickCount() at the last ping (elapsed ms -- see HeartbeatAgeSecs)
bool     g_hbArmed       = false;             // set by the first ping; never cleared
bool     g_hbRefusing    = false;             // latch so an episode logs once, not per order

// ---------------------------------------------------------------------------
// ZMQ context and sockets (module-level; created once)
// ---------------------------------------------------------------------------
Context g_ctx("ZeroMQ_Bridge");
Socket  g_push(g_ctx, ZMQ_PUSH);
// The REP socket is a POINTER (2026-09-08, TECH_DEBT #38k) so it can be torn
// down and recreated. A REP socket is a strict recv->send state machine: if a
// send ever fails, the socket is stuck expecting a send and every later recv
// fails, while the PUSH stream keeps flowing -- the feed looks alive and every
// order/close from the agent times out one at a time. Recreating the socket is
// the only way out short of a reattach.
Socket  *g_rep       = NULL;
bool     g_repBroken = false;   // set on a failed send; cleared by a successful rebind
datetime g_repRetryAt = 0;      // next rebind attempt (rate-limited, see RecreateRepSocket)

datetime g_lastPush = 0;

// PUSH back-pressure (TECH_DEBT #39j). SNDHWM is deliberately small -- about
// six snapshots at ~11 messages each -- so a consumer that stops draining costs
// DROPPED snapshots (counted, published on the account payload) rather than
// unbounded memory and, before 2026-09-08, a blocked timer.
#define PUSH_SNDHWM 64
long g_pushDropped  = 0;       // messages dropped because the send would have blocked
bool g_pushDropping = false;   // latch so an episode logs once at each edge

// ---------------------------------------------------------------------------
// TIMER WATCHDOG (2026-10-05)
// ---------------------------------------------------------------------------
// THE FAILURE IT COVERS. On 2026-10-05 two bridge starts came up DEAF: the
// primary terminal at its 07:01 boot and the spread-bet terminal after an
// 08:12 recompile. Both printed a clean "initialized", both held their ports
// (the agent's REQ connected and was accepted), and neither answered a ping or
// pushed a snapshot -- OnTimer, the only thing that serves REP and PUSH, never
// ran. Nothing was logged and the terminal's CPU was normal, so nothing on the
// MT4 side showed it; the agents waited 41 and 6 minutes until a human
// restarted the terminal. The MQL forum reports the same (thread 460780):
// OnTimer stops with no error, re-arming it from OnTick fails, and driving the
// work from OnTick keeps the EA alive.
//
// WHAT IT DOES. OnTimer stamps g_lastTimerMs at the end of every pass. OnTick,
// which MT4 delivers on each tick of the CHART's symbol whether or not the
// timer fires, reads that stamp; once the timer has been silent for
// TIMER_STALL_MS it runs the same ServiceBridge() pass itself, so REP and PUSH
// keep working at tick cadence until the timer returns. THE HEALTHY PATH IS
// UNCHANGED: while the timer runs, OnTick reads one clock and returns.
//
// LIMIT. If the EA thread is BLOCKED inside a call, OnTick queues behind it and
// cannot help. The log tells the cases apart next time:
//   "OnTimer SILENT ... (it has not fired once since init)" = the timer never
//      fired while the thread was alive -- the case covered here;
//   no "first timer pass" AND no SILENT line = the thread itself is stuck, or
//      the chart's symbol has not ticked (no OnTick either);
//   "first timer pass" but no "first push done" = stuck inside the first pass.
// (A REP-only bridge, EnablePush=false, never pushes, so it never prints that.)
#define TIMER_PERIOD_MS   100     // OnTimer cadence; keeps REP latency low
#define TIMER_STALL_MS    1000    // 10 missed periods before OnTick takes over
#define TIMER_REARM_AFTER_MS 10000 // silent this long before a re-arm is tried
#define TIMER_REARM_MS    60000   // then one re-arm per minute; also the stall-log rate limit
uint g_initMs        = 0;         // GetTickCount() at OnInit
uint g_lastTimerMs   = 0;         // GetTickCount() at the end of the last timer pass (OnInit's time until one runs)
bool g_timerFired    = false;     // a timer pass has run since OnInit
bool g_timerStalled  = false;     // latch: OnTick is serving the bridge
long g_tickServices  = 0;         // OnTick passes served during the current stall
uint g_lastRearmMs   = 0;         // GetTickCount() at the last re-arm attempt (0 = none this stall)
int  g_lastRearmOk   = -1;        // last re-arm result this stall: -1 none, 0 failed, 1 accepted
int  g_lastRearmErr  = 0;         // GetLastError() of that attempt
bool g_stallLogged   = false;     // this stall has printed its SILENT line
uint g_lastStallLogMs = 0;        // GetTickCount() at the last SILENT line (0 = never)
long g_quietStalls   = 0;         // short stalls not logged since the last SILENT line
bool g_firstPushDone = false;     // the first PushAllData() since OnInit has returned

// ---------------------------------------------------------------------------
// Per-ticket excursion tracking (2026-09-02)
//
// The Python agent's mfe_r/mae_r are a 5s poll of its ZMQ quote cache, so they
// are a FLOOR on the true excursion, not a measurement (bar-extreme adjudication
// put the understatement at median +0.048R, p90 +0.392R, max +1.854R). OnTimer
// already fires at 100ms while PushAllData() is gated to UpdateIntervalSec (3s),
// so the EA can carry high-water marks at 50x the Python sample rate and emit
// them on the EXISTING positions payload — no new message type, no extra traffic.
//
// The EA stays dumb: it emits RAW closing prices and does no R arithmetic. The
// agent maps Max/Min to favourable/adverse by direction, where the entry, the
// entry stop and the tested _price_dist_to_gbp conversion already live.
//
// Parallel arrays keyed by ticket; g_trkCount is the live length and ArraySize()
// is the capacity, which is never shrunk (a closed ticket frees its slot for the
// next one instead of reallocating). Position counts here are single digits, so
// the linear TrackFind() is cheaper than any index at 10 Hz.
// ---------------------------------------------------------------------------
int      g_trkTicket[];    // ticket id
double   g_trkMax[];       // highest CLOSING price seen since tracking began
double   g_trkMin[];       // lowest  CLOSING price seen since tracking began
datetime g_trkSince[];     // when tracking began for this ticket
int      g_trkSeen[];      // scratch, one pass only (0/1 — MQL4 bool[] has no
                           // precedent in this file and F7 is a manual step) — evicts tickets that closed
int      g_trkCount = 0;   // live entries occupy [0 .. g_trkCount-1]

// ---------------------------------------------------------------------------
// Symbol list loader — reads MQL4\Files\<SymbolListFile> if present
//
// Format: one symbol per line. Blank lines and lines starting with '#' are
// ignored. Returns a comma-separated string usable by StringSplit, or ""
// when the file is missing/empty (caller falls back to the extern SymbolList).
//
// This keeps the EA in sync with the scalper repo's symbols.txt — add a
// symbol there, run deploy_ea.bat (which also copies symbols.txt), reattach
// the EA, done. No EA recompile needed for symbol-list changes.
// ---------------------------------------------------------------------------
string LoadSymbolListFromFile(string fname)
{
   if (StringLen(fname) == 0) return "";
   int fh = FileOpen(fname, FILE_READ | FILE_TXT | FILE_ANSI);
   if (fh == INVALID_HANDLE) return "";

   string out = "";
   int count = 0;
   while (!FileIsEnding(fh))
   {
      string line = FileReadString(fh);
      StringTrimLeft(line);
      StringTrimRight(line);
      if (StringLen(line) == 0) continue;
      if (StringGetChar(line, 0) == '#') continue;
      if (count > 0) out += ",";
      out += line;
      count++;
   }
   FileClose(fh);
   if (count == 0) return "";
   Print("ZMQ_Bridge: loaded ", count, " symbols from ", fname);
   return out;
}

// ---------------------------------------------------------------------------
// Init / Deinit
// ---------------------------------------------------------------------------

// Known REP-port -> magic pairs, from the isolation table in the scalper's
// CLAUDE.md. 0 = an unknown port, which is not checked.
int ExpectedMagicForRepPort(int repPort)
{
   if (repPort == 5555) return 20260101;   // swing
   if (repPort == 5557) return 20260200;   // scalper, primary account
   if (repPort == 5559) return 20260300;   // scalper, manual account
   return 0;
}

int OnInit()
{
   string pushAddr = "tcp://*:" + IntegerToString(DataPushPort);
   string repAddr  = "tcp://*:" + IntegerToString(OrderRepPort);

   // A port and a magic are ONE choice (review 2026-09-08). Re-attaching resets
   // every input to the compiled defaults, which are the PRIMARY's; a terminal
   // that then binds its own ports with the wrong magic places orders that
   // RefuseIfNotOwned refuses to close or modify -- positions stranded on their
   // broker bracket. Refuse to start on a KNOWN pairing that disagrees, while
   // the operator is still at the terminal to see it.
   int expectedMagic = ExpectedMagicForRepPort(OrderRepPort);
   if (expectedMagic > 0 && expectedMagic != MagicNumber)
   {
      Print("ZMQ_Bridge: REFUSING TO START -- OrderRepPort ", OrderRepPort,
            " pairs with MagicNumber ", expectedMagic, " but the input is ", MagicNumber,
            " (inputs reset by a re-attach? set them in Properties -> Inputs)");
      Alert("ZMQ_Bridge: port/magic mismatch on REP ", OrderRepPort, " -- NOT started");
      return INIT_PARAMETERS_INCORRECT;
   }

   // SNDHWM must be set BEFORE bind to apply to the pipes bind creates.
   g_push.setSendHighWaterMark(PUSH_SNDHWM);
   if (!g_push.bind(pushAddr)) { Print("ZMQ_Bridge: PUSH bind failed on ", pushAddr); return INIT_FAILED; }
   g_push.setLinger(0);

   g_rep = new Socket(g_ctx, ZMQ_REP);
   g_rep.setLinger(0);
   if (!g_rep.bind(repAddr))   { Print("ZMQ_Bridge: REP bind failed on ",  repAddr);  return INIT_FAILED; }
   g_repBroken  = false;
   g_repRetryAt = 0;

   // Override extern SymbolList with the file-based list if present
   string loaded = LoadSymbolListFromFile(SymbolListFile);
   if (StringLen(loaded) > 0)
   {
      SymbolList = loaded;
      Print("ZMQ_Bridge: SymbolList <- ", SymbolList, " (from ", SymbolListFile, ")");
   }
   else
   {
      Print("ZMQ_Bridge: SymbolList <- ", SymbolList, " (extern fallback; ", SymbolListFile, " not found)");
   }

   Print("ZMQ_Bridge v1.0 started — PUSH=", pushAddr, "  REP=", repAddr);
   // The dead-man contract starts DISARMED on every attach and is armed by the
   // first ping, so a reattach can never inherit a stale clock and refuse the
   // agent's first order.
   g_lastHeartbeatMs = 0;
   g_hbArmed         = false;
   g_hbRefusing    = false;
   if (HeartbeatTimeoutSec > 0)
      Print("ZMQ_Bridge: dead-man heartbeat ready — arms on the first ping, ",
            "timeout ", HeartbeatTimeoutSec, "s (new orders only; close/modify ",
            "are never gated)");
   else
      Print("ZMQ_Bridge: dead-man heartbeat DISABLED (HeartbeatTimeoutSec=0)");

   // Watchdog state is reset HERE, not only at its declaration: a timeframe or
   // inputs change runs OnDeinit/OnInit WITHOUT reloading the program, so the
   // globals would otherwise carry the previous instance's clock.
   g_initMs        = GetTickCount();
   g_lastTimerMs   = g_initMs;
   g_timerFired    = false;
   g_timerStalled  = false;
   g_tickServices  = 0;
   g_lastRearmMs   = 0;
   g_lastRearmOk   = -1;
   g_lastRearmErr  = 0;
   g_stallLogged   = false;
   g_lastStallLogMs = 0;
   g_quietStalls   = 0;
   g_firstPushDone = false;
   // The return was ignored until 2026-10-05. A failure is logged, not fatal:
   // refusing to start would leave NOTHING serving the agent, while OnTick
   // can still serve it (see TIMER WATCHDOG).
   ResetLastError();
   if (!EventSetMillisecondTimer(TIMER_PERIOD_MS))
      Print("ZMQ_Bridge: EventSetMillisecondTimer(", TIMER_PERIOD_MS, ") FAILED (err ",
            GetLastError(), ") -- OnTick will serve REP/PUSH until a timer pass runs");

   // Do NOT call PushAllData() here. Calling it in OnInit blocks the MT4 main
   // thread while loading indicator history for every symbol in SymbolList
   // across M15/H1/H4 timeframes, causing the terminal to freeze until all
   // history is fetched from disk. The timer fires within 100ms anyway.
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   g_push.unbind("tcp://*:" + IntegerToString(DataPushPort));
   if (g_rep != NULL)
   {
      g_rep.unbind("tcp://*:" + IntegerToString(OrderRepPort));
      delete g_rep;
      g_rep = NULL;
   }
   Print("ZMQ_Bridge: shutdown (reason=", reason, ")");
}

// ---------------------------------------------------------------------------
// Timer — rate-limited data push + non-blocking REP drain
// ---------------------------------------------------------------------------

void OnTimer()
{
   uint start = GetTickCount();
   if (g_timerStalled)
   {
      // RESUMED pairs with a printed SILENT line; a stall that was not logged
      // (rate limit) is only counted, and reported on the next SILENT line.
      if (g_stallLogged)
         Print("ZMQ_Bridge: OnTimer RESUMED after ", start - g_lastTimerMs, "ms silent (",
               g_tickServices, " OnTick passes served REP/PUSH meanwhile)");
      else
         g_quietStalls++;
   }
   if (!g_timerFired)
      Print("ZMQ_Bridge: first timer pass ", start - g_initMs, "ms after init");
   g_timerFired   = true;
   g_timerStalled = false;
   g_tickServices = 0;

   ServiceBridge();

   // Stamped at the END of the pass, so a slow pass (the first push can load
   // history for every symbol) never reads as a silent timer.
   g_lastTimerMs = GetTickCount();
}

// ---------------------------------------------------------------------------
// Tick — the timer watchdog (see TIMER WATCHDOG). While the timer runs this is
// one clock read and a return; it serves the bridge only once the timer has
// been silent for TIMER_STALL_MS. Ticks arrive only for the CHART's symbol, so
// in this mode REP latency is the time to that symbol's next tick.
// ---------------------------------------------------------------------------

void OnTick()
{
   uint now    = GetTickCount();
   uint silent = now - g_lastTimerMs;
   if (silent < (uint)TIMER_STALL_MS) return;   // the timer is serving the bridge

   if (!g_timerStalled)
   {
      g_timerStalled = true;
      g_tickServices = 0;
      g_lastRearmMs  = 0;
      g_lastRearmOk  = -1;
      g_lastRearmErr = 0;
      g_stallLogged  = false;
   }

   // SILENT at most once a minute -- a timer that keeps slipping just past
   // TIMER_STALL_MS would otherwise print a SILENT/RESUMED pair per slip -- but
   // always once the stall is long enough to be a real fault.
   if (!g_stallLogged &&
       (g_lastStallLogMs == 0 || now - g_lastStallLogMs >= (uint)TIMER_REARM_MS ||
        silent >= (uint)TIMER_REARM_AFTER_MS))
   {
      g_stallLogged    = true;
      g_lastStallLogMs = (now == 0) ? 1 : now;
      Print("ZMQ_Bridge: OnTimer SILENT for ", silent, "ms",
            (g_timerFired ? "" : " (it has not fired once since init)"),
            (g_quietStalls > 0 ? " (+" + IntegerToString(g_quietStalls) +
                                 " shorter stalls not logged)" : ""),
            " -- serving REP/PUSH from OnTick until it resumes");
      g_quietStalls = 0;
   }

   // Re-arm only once the timer has been silent TIMER_REARM_AFTER_MS, then at
   // most once a minute. NO EventKillTimer first: a timer can be silent this
   // long and still be ALIVE (boot-time history sync, a stalled terminal, a
   // laptop resuming), and killing it when the set then fails -- the forum
   // reports a set from OnTick fails -- would leave the bridge exactly as deaf
   // as the incident, caused by the watchdog. A bare set replaces the timer or
   // fails harmlessly. Logged on the first attempt of a stall and whenever the
   // result changes; the RESUMED line says whether the timer came back.
   if (silent >= (uint)TIMER_REARM_AFTER_MS &&
       (g_lastRearmMs == 0 || now - g_lastRearmMs >= (uint)TIMER_REARM_MS))
   {
      g_lastRearmMs = (now == 0) ? 1 : now;
      ResetLastError();
      int ok  = EventSetMillisecondTimer(TIMER_PERIOD_MS) ? 1 : 0;
      int err = GetLastError();
      if (ok != g_lastRearmOk || err != g_lastRearmErr)
         Print("ZMQ_Bridge: timer re-arm from OnTick ", (ok == 1 ? "accepted" : "FAILED"),
               " (err ", err, ") -- retried every ", TIMER_REARM_MS / 1000,
               "s while the stall lasts; logged again only if the result changes");
      g_lastRearmOk  = ok;
      g_lastRearmErr = err;
   }

   g_tickServices++;
   ServiceBridge();
}

// ONE pass of the bridge's work, shared by OnTimer and the OnTick watchdog so
// the two can never diverge. Its order is the money path's order; see below.
void ServiceBridge()
{
   // A REP socket wedged by a failed send (see g_repBroken) is rebuilt here,
   // rate-limited, BEFORE the drain so a successful rebind serves this pass.
   if (g_repBroken) RecreateRepSocket();

   // Drain all pending REP requests without blocking -- FIRST (TECH_DEBT #39j).
   // Until 2026-09-08 the data push ran ahead of this drain, so command latency
   // depended on the data path: a blocking PUSH send parked the whole timer and
   // no close or modify could be served while it waited. The push is now
   // NOBLOCK (see SendPush) AND behind the drain, so the money path never waits
   // on the data path.
   while (ProcessREPOnce()) {}

   // Data push, every UpdateIntervalSec. EnablePush=false => REP-only bridge.
   if (EnablePush && TimeCurrent() - g_lastPush >= UpdateIntervalSec)
   {
      uint pushStart = GetTickCount();
      PushAllData();
      g_lastPush = TimeCurrent();
      if (!g_firstPushDone)
      {
         g_firstPushDone = true;
         Print("ZMQ_Bridge: first push done in ", GetTickCount() - pushStart, "ms");
      }
   }

   // Excursion tracking runs LAST, AFTER the REP drain — never before it.
   // MT4 is single-threaded and OnTimer already pushes data before draining the
   // order socket; anything inserted ahead of the drain lengthens the MONEY PATH
   // (order send->ack is 165ms median and this pass is the only thing servicing
   // REP). Placing it here makes that structural instead of a claim. DO NOT MOVE
   // THIS CALL UP — the harm would be silent, showing up only as slower fills.
   UpdateExcursionTracking();
}

bool ProcessREPOnce()
{
   if (g_rep == NULL || g_repBroken) return false;

   ZmqMsg request;
   if (!g_rep.recv(request, true))   // true = NOBLOCK; returns false if no msg
      return false;

   string cmd      = request.getData();
   string response = ProcessCommand(cmd);

   // THE SEND IS CHECKED (TECH_DEBT #38k). An unchecked failure here used to
   // leave the socket in the send-expected state forever: recv then fails on
   // every timer pass, PUSH keeps streaming, and the agent sees a live feed
   // whose every order and close times out. The command HAS been executed by
   // this point (an order may have filled) -- the agent's timeout path already
   // treats that as "fill uncertain" and adopts the position, so the honest
   // recovery is to rebuild the socket, not to retry the send.
   if (!g_rep.send(response))
   {
      Print("ZMQ_Bridge: REP send FAILED (zmq errno ", Zmq::errorNumber(), " ",
            Zmq::errorMessage(), ") after cmd=", ExtractJsonValue(cmd, "cmd"),
            " -- socket wedged; rebuilding REP on the next timer pass");
      g_repBroken  = true;
      g_repRetryAt = 0;   // first rebuild attempt is immediate
      return false;
   }
   return true;
}

// Tear down and rebind the REP socket after a failed send. Rate-limited to one
// attempt per 5s because a rebind can legitimately fail for a short while
// (Windows keeps a listener's port reserved briefly after close); each failure
// is logged so a REP that stays dead is visible in the Experts log rather than
// only as agent-side timeouts. Until the rebind succeeds the bridge serves NO
// commands -- which is exactly the state it was already in.
void RecreateRepSocket()
{
   if (TimeLocal() < g_repRetryAt) return;
   g_repRetryAt = TimeLocal() + 5;

   string repAddr = "tcp://*:" + IntegerToString(OrderRepPort);
   if (g_rep != NULL)
   {
      g_rep.unbind(repAddr);
      delete g_rep;
      g_rep = NULL;
   }
   g_rep = new Socket(g_ctx, ZMQ_REP);
   g_rep.setLinger(0);
   if (!g_rep.bind(repAddr))
   {
      Print("ZMQ_Bridge: REP rebind FAILED on ", repAddr, " (zmq errno ",
            Zmq::errorNumber(), " ", Zmq::errorMessage(),
            ") -- will retry in 5s; NO commands served until then");
      return;
   }
   g_repBroken = false;
   Print("ZMQ_Bridge: REP socket recreated on ", repAddr, " -- commands accepted again");
}

// ---------------------------------------------------------------------------
// Excursion tracking — high-water marks per open ticket, updated every OnTimer
// ---------------------------------------------------------------------------

// Slot index for a ticket, or -1 if it is not being tracked.
int TrackFind(int ticket)
{
   for (int i = 0; i < g_trkCount; i++)
      if (g_trkTicket[i] == ticket) return i;
   return -1;
}

// Sample every open market position at the price it would actually CLOSE at —
// bid for a BUY, ask for a SELL — and carry the running max/min. Called from
// OnTimer AFTER the REP drain (see the comment there); nothing in here touches
// the order path, sends on a socket, or modifies an order.
void UpdateExcursionTracking()
{
   // Mark every tracked ticket unseen. Anything still unseen after the scan has
   // closed and its slot is reclaimed below, so the arrays cannot grow forever.
   for (int i = 0; i < g_trkCount; i++)
      g_trkSeen[i] = 0;

   for (int p = 0; p < OrdersTotal(); p++)
   {
      if (!OrderSelect(p, SELECT_BY_POS, MODE_TRADES)) continue;
      if (OrderType() > 1) continue;   // skip pending — matches BuildPositionsJson

      int tk  = OrderTicket();
      int idx = TrackFind(tk);

      // Mark seen BEFORE the quote check. The position is demonstrably still
      // open, so the slot must survive even if this pass cannot price it —
      // otherwise a single bad quote would evict the ticket and re-seed its
      // high-water marks from the current price, silently losing the excursion.
      if (idx >= 0) g_trkSeen[idx] = 1;

      string sym = OrderSymbol();
      double px  = (OrderType() == OP_BUY) ? MarketInfo(sym, MODE_BID)
                                           : MarketInfo(sym, MODE_ASK);
      // A symbol with no quote yet returns 0. Seeding a high-water mark from
      // zero would report a MinPrice of 0 forever, so hold what we have rather
      // than record it — absent is not a measurement.
      if (px <= 0) continue;

      if (idx < 0)
      {
         // New ticket. Grow only when capacity is actually short; a slot freed
         // by a closed ticket is reused as-is.
         idx = g_trkCount;
         g_trkCount++;
         if (ArraySize(g_trkTicket) < g_trkCount)
         {
            ArrayResize(g_trkTicket, g_trkCount);
            ArrayResize(g_trkMax,    g_trkCount);
            ArrayResize(g_trkMin,    g_trkCount);
            ArrayResize(g_trkSince,  g_trkCount);
            ArrayResize(g_trkSeen,   g_trkCount);
         }
         g_trkTicket[idx] = tk;
         g_trkMax[idx]    = px;
         g_trkMin[idx]    = px;
         g_trkSince[idx]  = TimeCurrent();
         g_trkSeen[idx]   = 1;      // explicit, so a reused slot is never stale
      }
      else
      {
         if (px > g_trkMax[idx]) g_trkMax[idx] = px;
         if (px < g_trkMin[idx]) g_trkMin[idx] = px;
      }
   }

   // Compact — keep the seen entries in order, drop the rest. g_trkCount falls;
   // the allocated capacity is deliberately left alone for reuse.
   int w = 0;
   for (int r = 0; r < g_trkCount; r++)
   {
      if (g_trkSeen[r] == 0) continue;
      if (w != r)
      {
         g_trkTicket[w] = g_trkTicket[r];
         g_trkMax[w]    = g_trkMax[r];
         g_trkMin[w]    = g_trkMin[r];
         g_trkSince[w]  = g_trkSince[r];
      }
      w++;
   }
   g_trkCount = w;
}

// ---------------------------------------------------------------------------
// Data push — one PUSH message per symbol, then account + positions
// ---------------------------------------------------------------------------

void PushAllData()
{
   string parts[];
   int n = StringSplit(SymbolList, ',', parts);
   for (int i = 0; i < n; i++)
   {
      string sym = parts[i];
      StringTrimLeft(sym);
      StringTrimRight(sym);
      if (StringLen(sym) == 0) continue;
      string json = BuildSymbolJson(sym);
      if (StringLen(json) > 2)
      {
         ZmqMsg msg(json);
         SendPush(msg);
      }
   }

   string accountJson = BuildAccountJson();
   ZmqMsg accMsg(accountJson);
   SendPush(accMsg);

   string posJson = BuildPositionsJson();
   ZmqMsg posMsg(posJson);
   SendPush(posMsg);
}

// NOBLOCK push (TECH_DEBT #39j). A PUSH socket with no peer, or a peer past
// the high-water mark, BLOCKS a plain send -- and OnTimer is the only thing
// serving the order socket. With ZMQ_DONTWAIT the send fails instead: the
// message is dropped (the next snapshot is UpdateIntervalSec away), counted,
// and logged once per episode at each edge.
void SendPush(ZmqMsg &msg)
{
   if (g_push.send(msg, true))
   {
      if (g_pushDropping)
      {
         Print("ZMQ_Bridge: PUSH consumer draining again after ", g_pushDropped,
               " dropped messages in total");
         g_pushDropping = false;
      }
      return;
   }
   g_pushDropped++;
   if (!g_pushDropping)
   {
      Print("ZMQ_Bridge: PUSH send would block (no consumer draining, zmq errno ",
            Zmq::errorNumber(), ") -- dropping snapshots until it resumes");
      g_pushDropping = true;
   }
}

// ---------------------------------------------------------------------------
// JSON helper — wrap one key/string-value pair: "key":"value"
// ---------------------------------------------------------------------------

string JStr(string key, string val)
{
   return "\"" + key + "\":\"" + val + "\"";
}

// ---------------------------------------------------------------------------
// Symbol data builder — all fields identical to ClaudeDataExport.mq4
// ---------------------------------------------------------------------------

string BuildSymbolJson(string sym)
{
   int    tf     = PERIOD_H1;
   int    digits = (int)MarketInfo(sym, MODE_DIGITS);
   double ask    = MarketInfo(sym, MODE_ASK);
   double bid    = MarketInfo(sym, MODE_BID);
   double point  = MarketInfo(sym, MODE_POINT);
   double spread = MarketInfo(sym, MODE_SPREAD) * point;
   // THIS symbol's last quote time (TECH_DEBT #38h). `LastUpdate` below is
   // TimeCurrent(), the last tick on ANY symbol, so a symbol whose quotes have
   // stopped (outside its session, a lapsed Market Watch subscription) kept a
   // frozen Bid/Ask under a fresh-looking timestamp and passed the agent's
   // pre-order staleness check. TickAgeSecs is the difference in SERVER seconds,
   // so it is immune to the broker-DST parsing problem (#38a) that a wall-clock
   // comparison of LastTick would inherit. An unknown symbol reads MODE_TIME 0,
   // i.e. an enormous age -- the fail-safe direction.
   datetime lastTick = (datetime)MarketInfo(sym, MODE_TIME);
   long     tickAge  = (lastTick > 0) ? (long)(TimeCurrent() - lastTick) : 999999;

   // 1H EMAs
   double ema8_cur   = iMA(sym, tf,  8, 0, MODE_EMA, PRICE_CLOSE, 0);
   double ema8_prev  = iMA(sym, tf,  8, 0, MODE_EMA, PRICE_CLOSE, 1);
   double ema21_cur  = iMA(sym, tf, 21, 0, MODE_EMA, PRICE_CLOSE, 0);
   double ema21_prev = iMA(sym, tf, 21, 0, MODE_EMA, PRICE_CLOSE, 1);
   double ema50_cur  = iMA(sym, tf, 50, 0, MODE_EMA, PRICE_CLOSE, 0);

   // 15M EMAs
   double ema8_15m_cur   = iMA(sym, PERIOD_M15,  8, 0, MODE_EMA, PRICE_CLOSE, 0);
   double ema8_15m_prev  = iMA(sym, PERIOD_M15,  8, 0, MODE_EMA, PRICE_CLOSE, 1);
   double ema21_15m_cur  = iMA(sym, PERIOD_M15, 21, 0, MODE_EMA, PRICE_CLOSE, 0);
   double ema21_15m_prev = iMA(sym, PERIOD_M15, 21, 0, MODE_EMA, PRICE_CLOSE, 1);
   double ema50_15m      = iMA(sym, PERIOD_M15, 50, 0, MODE_EMA, PRICE_CLOSE, 0);

   // 4H EMA50
   double ema50_4h = iMA(sym, PERIOD_H4, 50, 0, MODE_EMA, PRICE_CLOSE, 0);

   // Trend / cross strings
   string trend_1h  = (bid > ema50_cur) ? "BULLISH" : ((bid < ema50_cur) ? "BEARISH" : "NEUTRAL");
   string trend_4h  = (bid > ema50_4h)  ? "BULLISH" : ((bid < ema50_4h)  ? "BEARISH" : "NEUTRAL");
   string trend_15m = (bid > ema50_15m) ? "BULLISH" : ((bid < ema50_15m) ? "BEARISH" : "NEUTRAL");

   string cross_1h;
   if      (ema8_prev <= ema21_prev && ema8_cur > ema21_cur)  cross_1h = "BULLISH_CROSS";
   else if (ema8_prev >= ema21_prev && ema8_cur < ema21_cur)  cross_1h = "BEARISH_CROSS";
   else if (ema8_cur > ema21_cur)                              cross_1h = "ABOVE";
   else                                                         cross_1h = "BELOW";

   string cross_15m;
   if      (ema8_15m_prev <= ema21_15m_prev && ema8_15m_cur > ema21_15m_cur)  cross_15m = "BULLISH_CROSS";
   else if (ema8_15m_prev >= ema21_15m_prev && ema8_15m_cur < ema21_15m_cur)  cross_15m = "BEARISH_CROSS";
   else if (ema8_15m_cur > ema21_15m_cur)                                      cross_15m = "ABOVE";
   else                                                                          cross_15m = "BELOW";

   // Current and previous 1H bars
   datetime t0 = iTime(sym, tf, 0);
   double o0 = iOpen(sym, tf, 0), h0 = iHigh(sym, tf, 0);
   double l0 = iLow(sym,  tf, 0), c0 = iClose(sym, tf, 0);
   datetime t1 = iTime(sym, tf, 1);
   double o1 = iOpen(sym, tf, 1), h1 = iHigh(sym, tf, 1);
   double l1 = iLow(sym,  tf, 1), c1 = iClose(sym, tf, 1);

   // RSI(14) single value + 10-bar array
   double rsi14 = iRSI(sym, PERIOD_H1, 14, PRICE_CLOSE, 1);
   string rsiArr = "";
   for (int b = 1; b <= 10; b++)
   {
      if (b > 1) rsiArr += ",";
      rsiArr += DoubleToString(iRSI(sym, PERIOD_H1, 14, PRICE_CLOSE, b), 2);
   }

   // Volume array (20 bars)
   string volArr = "";
   for (int b = 1; b <= 20; b++)
   {
      if (b > 1) volArr += ",";
      volArr += IntegerToString((long)iVolume(sym, PERIOD_H1, b));
   }

   // ADX
   double adx14_1h = iADX(sym, PERIOD_H1, 14, PRICE_CLOSE, MODE_MAIN, 1);
   double adx14_4h = iADX(sym, PERIOD_H4, 14, PRICE_CLOSE, MODE_MAIN, 1);

   // 30-bar H/L/C arrays (bar 0 = forming, bar 1 = last closed)
   string highArr = "", lowArr = "", closeArr = "";
   for (int b = 0; b <= 29; b++)
   {
      if (b > 0) { highArr += ","; lowArr += ","; closeArr += ","; }
      highArr  += DoubleToString(iHigh( sym, tf, b), digits);
      lowArr   += DoubleToString(iLow(  sym, tf, b), digits);
      closeArr += DoubleToString(iClose(sym, tf, b), digits);
   }

   // ATR
   double atr14_1h = iATR(sym, PERIOD_H1, 14, 1);
   double atr14_4h = iATR(sym, PERIOD_H4, 14, 1);

   // Stochastic(14,3,3)
   double stoch_k = iStochastic(sym, PERIOD_H1, 14, 3, 3, MODE_SMA, 0, MODE_MAIN,   1);
   double stoch_d = iStochastic(sym, PERIOD_H1, 14, 3, 3, MODE_SMA, 0, MODE_SIGNAL, 1);

   // MACD(12,26,9) histogram — bar1 and bar2
   double macd_h1 = iMACD(sym, PERIOD_H1, 12, 26, 9, PRICE_CLOSE, MODE_MAIN,   1)
                  - iMACD(sym, PERIOD_H1, 12, 26, 9, PRICE_CLOSE, MODE_SIGNAL, 1);
   double macd_h2 = iMACD(sym, PERIOD_H1, 12, 26, 9, PRICE_CLOSE, MODE_MAIN,   2)
                  - iMACD(sym, PERIOD_H1, 12, 26, 9, PRICE_CLOSE, MODE_SIGNAL, 2);

   // Asian session range (broker 03:00-09:00 = UTC 00:00-06:00)
   double asian_high = 0, asian_low = DBL_MAX;
   int td = TimeDay(TimeCurrent()), tm = TimeMonth(TimeCurrent()), ty = TimeYear(TimeCurrent());
   for (int ab = 1; ab <= 30; ab++)
   {
      datetime abt = iTime(sym, PERIOD_H1, ab);
      int abh = TimeHour(abt);
      if (TimeDay(abt) == td && TimeMonth(abt) == tm && TimeYear(abt) == ty
          && abh >= 3 && abh <= 9)
      {
         asian_high = MathMax(asian_high, iHigh(sym, PERIOD_H1, ab));
         asian_low  = MathMin(asian_low,  iLow( sym, PERIOD_H1, ab));
      }
   }
   if (asian_high == 0 || asian_low == DBL_MAX) { asian_high = 0; asian_low = 0; }

   // M15 arrays — 30 closed bars. Bumped 8->30 on 2026-06-24 for the M15 gold cohort:
   // CONNORS_RSI2_M15 computes RSI(2) in Python from these bars, and >=16 closed bars
   // are needed to match the full-history backtest RSI (8 bars flips the oversold/
   // overbought decision ~1.4% of the time; 16+ is bit-identical). 30 gives margin and
   // headroom for any future Python-computed M15 indicator. HEIKIN_STREAK_M15 (n=5 HA)
   // and PULLBACK_M15 (6-bar lookback) are unaffected. Opens added 2026-05 for Heikin Ashi.
   string m15O = "", m15C = "", m15H = "", m15L = "", m15T = "";
   for (int b = 1; b <= 30; b++)
   {
      if (b > 1) { m15O += ","; m15C += ","; m15H += ","; m15L += ","; m15T += ","; }
      m15O += DoubleToString(iOpen( sym, PERIOD_M15, b), digits);
      m15C += DoubleToString(iClose(sym, PERIOD_M15, b), digits);
      m15H += DoubleToString(iHigh( sym, PERIOD_M15, b), digits);
      m15L += DoubleToString(iLow(  sym, PERIOD_M15, b), digits);
      m15T += TimeToString(iTime(sym, PERIOD_M15, b), TIME_DATE|TIME_MINUTES);
   }
   double atr14_m15 = iATR(sym, PERIOD_M15, 14, 1);

   // D1 arrays -- 61 CLOSED daily bars, most recent first (bar 0 = the forming
   // day, skipped; bars 1-61 published). Added 2026-10-04 for roadmap item D5,
   // day and regime context on the agent's entry-features snapshot: the prior
   // day's high/low/close, the 20-day average daily range and the 5-day/60-day
   // range ratio (60 ranges need 60 closed days; the 61st is headroom for a true
   // range that reads the previous close). READ-ONLY OBSERVABILITY: no detector
   // reads these keys and no trading decision may depend on them.
   // THE BROKER DAY ENDS AT 17:00 NEW YORK. The server clock is NY + 7 h, so a
   // D1 bar runs 17:00 -> 17:00 New York and BarTimes_D1 reads 00:00 BROKER
   // time -- neither the UTC nor the London midnight.
   // MISSING HISTORY: with no D1 history loaded, iHigh/iLow/iClose return 0 and
   // iTime returns 0, which TimeToString renders as "1970.01.01 00:00". Both are
   // published as-is -- no retry, no Sleep, nothing that could hold up OnTimer
   // and the order socket behind it -- so the agent must read a 0 price and the
   // 1970 epoch as MISSING, never as a level. MT4 requests the history on that
   // first call, so a later push normally carries real bars.
   // PAYLOAD: ~61 x 4 values x ~10 chars = ~2.5 KB per symbol per push, against
   // the M1 block's ~14 KB.
   string d1H = "", d1L = "", d1C = "", d1T = "";
   for (int bd = 1; bd <= 61; bd++)
   {
      if (bd > 1) { d1H += ","; d1L += ","; d1C += ","; d1T += ","; }
      d1H += DoubleToString(iHigh( sym, PERIOD_D1, bd), digits);
      d1L += DoubleToString(iLow(  sym, PERIOD_D1, bd), digits);
      d1C += DoubleToString(iClose(sym, PERIOD_D1, bd), digits);
      d1T += TimeToString(iTime(sym, PERIOD_D1, bd), TIME_DATE|TIME_MINUTES);
   }

   // M5 arrays — 150 closed bars (bar 0 = forming, skipped; bars 1-150 published).
   // Bumped 40->150 on 2026-06-28 for TILSON_CROSS_M5: the agent computes a Tilson
   // T3(21) in Python from these closes, and T3 is a 6-cascade EMA that needs ~80
   // converged bars (40 is unconverged — sweep_tilson_window.py). 150 gives margin;
   // the detector caps at the most-recent 80. (Mirrors the M15 8->30 CONNORS bump.)
   // Still ample for EMA(21)/BB(20)/RSI(14). Opens added 2026-05 for M5 HA/candles.
   string m5O = "", m5C = "", m5H = "", m5L = "", m5T = "";
   for (int b5 = 1; b5 <= 150; b5++)
   {
      if (b5 > 1) { m5O += ","; m5C += ","; m5H += ","; m5L += ","; m5T += ","; }
      m5O += DoubleToString(iOpen( sym, PERIOD_M5, b5), digits);
      m5C += DoubleToString(iClose(sym, PERIOD_M5, b5), digits);
      m5H += DoubleToString(iHigh( sym, PERIOD_M5, b5), digits);
      m5L += DoubleToString(iLow(  sym, PERIOD_M5, b5), digits);
      m5T += TimeToString(iTime(sym, PERIOD_M5, b5), TIME_DATE|TIME_MINUTES);
   }
   double atr14_m5  = iATR(sym, PERIOD_M5, 14, 1);

   // M1 arrays — 300 closed bars for the SNIPER_M1 composer (Phase 3 SHADOW,
   // EURUSD only). Knob preset: pivot 25/25, sweep 30, MSS/FVG 100 — needs
   // ≥250 closed bars per push. UNTESTED at this scale: 300 × 4 OHLC × ~12
   // chars ≈ 14 KB per symbol per push; watch journal for truncation.
   string m1O = "", m1C = "", m1H = "", m1L = "", m1T = "";
   for (int b1 = 1; b1 <= 300; b1++)
   {
      if (b1 > 1) { m1O += ","; m1C += ","; m1H += ","; m1L += ","; m1T += ","; }
      m1O += DoubleToString(iOpen( sym, PERIOD_M1, b1), digits);
      m1C += DoubleToString(iClose(sym, PERIOD_M1, b1), digits);
      m1H += DoubleToString(iHigh( sym, PERIOD_M1, b1), digits);
      m1L += DoubleToString(iLow(  sym, PERIOD_M1, b1), digits);
      m1T += TimeToString(iTime(sym, PERIOD_M1, b1), TIME_DATE|TIME_MINUTES);
   }
   double atr14_m1  = iATR(sym, PERIOD_M1, 14, 1);
   double ema8_m5   = iMA(sym, PERIOD_M5,  8, 0, MODE_EMA, PRICE_CLOSE, 0);
   double ema8_m5p  = iMA(sym, PERIOD_M5,  8, 0, MODE_EMA, PRICE_CLOSE, 1);
   double ema21_m5  = iMA(sym, PERIOD_M5, 21, 0, MODE_EMA, PRICE_CLOSE, 0);
   double ema21_m5p = iMA(sym, PERIOD_M5, 21, 0, MODE_EMA, PRICE_CLOSE, 1);
   double ema50_m5  = iMA(sym, PERIOD_M5, 50, 0, MODE_EMA, PRICE_CLOSE, 0);
   string trend_m5  = (bid > ema50_m5) ? "BULLISH" : ((bid < ema50_m5) ? "BEARISH" : "NEUTRAL");
   string cross_m5;
   if      (ema8_m5p <= ema21_m5p && ema8_m5 > ema21_m5) cross_m5 = "BULLISH_CROSS";
   else if (ema8_m5p >= ema21_m5p && ema8_m5 < ema21_m5) cross_m5 = "BEARISH_CROSS";
   else if (ema8_m5 > ema21_m5)                           cross_m5 = "ABOVE";
   else                                                    cross_m5 = "BELOW";

   // Build JSON — all values as strings (matches existing file-format parsing in agent.py)
   string j = "{";
   j += JStr("type",              "symbol_data")                                   + ",";
   j += JStr("Symbol",            sym)                                              + ",";
   j += JStr("Ask",               DoubleToString(ask, digits))                     + ",";
   j += JStr("Bid",               DoubleToString(bid, digits))                     + ",";
   j += JStr("Spread",            DoubleToString(spread, digits))                  + ",";
   j += JStr("EMA8_1H",           DoubleToString(ema8_cur, digits))                + ",";
   j += JStr("EMA8_1H_Prev",      DoubleToString(ema8_prev, digits))               + ",";
   j += JStr("EMA21_1H",          DoubleToString(ema21_cur, digits))               + ",";
   j += JStr("EMA21_1H_Prev",     DoubleToString(ema21_prev, digits))              + ",";
   j += JStr("EMA50_1H",          DoubleToString(ema50_cur, digits))               + ",";
   j += JStr("EMA50_4H",          DoubleToString(ema50_4h, digits))                + ",";
   j += JStr("Trend_4H",          trend_4h)                                        + ",";
   j += JStr("EMA8_15M",          DoubleToString(ema8_15m_cur, digits))            + ",";
   j += JStr("EMA21_15M",         DoubleToString(ema21_15m_cur, digits))           + ",";
   j += JStr("EMA50_15M",         DoubleToString(ema50_15m, digits))               + ",";
   j += JStr("Trend_15M",         trend_15m)                                       + ",";
   j += JStr("Cross_15M",         cross_15m)                                       + ",";
   j += JStr("EMA_Cross",         cross_1h)                                        + ",";
   j += JStr("Trend_1H",          trend_1h)                                        + ",";
   j += JStr("Bar0_Time",         TimeToString(t0, TIME_DATE|TIME_MINUTES))        + ",";
   j += JStr("Bar0_Open",         DoubleToString(o0, digits))                      + ",";
   j += JStr("Bar0_High",         DoubleToString(h0, digits))                      + ",";
   j += JStr("Bar0_Low",          DoubleToString(l0, digits))                      + ",";
   j += JStr("Bar0_Close",        DoubleToString(c0, digits))                      + ",";
   j += JStr("Bar1_Time",         TimeToString(t1, TIME_DATE|TIME_MINUTES))        + ",";
   j += JStr("Bar1_Open",         DoubleToString(o1, digits))                      + ",";
   j += JStr("Bar1_High",         DoubleToString(h1, digits))                      + ",";
   j += JStr("Bar1_Low",          DoubleToString(l1, digits))                      + ",";
   j += JStr("Bar1_Close",        DoubleToString(c1, digits))                      + ",";
   j += JStr("RSI14_1H",          DoubleToString(rsi14, 2))                        + ",";
   j += JStr("RSI_1H",            rsiArr)                                          + ",";
   j += JStr("Volume_1H",         volArr)                                          + ",";
   j += JStr("ADX14_1H",          DoubleToString(adx14_1h, 2))                     + ",";
   j += JStr("ADX14_4H",          DoubleToString(adx14_4h, 2))                     + ",";
   j += JStr("BarHighs_1H",       highArr)                                         + ",";
   j += JStr("BarLows_1H",        lowArr)                                          + ",";
   j += JStr("BarCloses_1H",      closeArr)                                        + ",";
   j += JStr("ATR14_1H",          DoubleToString(atr14_1h, digits))                + ",";
   j += JStr("ATR14_4H",          DoubleToString(atr14_4h, digits))                + ",";
   j += JStr("Stoch_K_1H",        DoubleToString(stoch_k, 2))                      + ",";
   j += JStr("Stoch_D_1H",        DoubleToString(stoch_d, 2))                      + ",";
   j += JStr("MACD_Hist_1H",      DoubleToString(macd_h1, digits + 2))             + ",";
   j += JStr("MACD_Hist_1H_Prev", DoubleToString(macd_h2, digits + 2))             + ",";
   j += JStr("Asian_High",        DoubleToString(asian_high, digits))              + ",";
   j += JStr("Asian_Low",         DoubleToString(asian_low, digits))               + ",";
   j += JStr("BarOpens_M15",      m15O)                                            + ",";
   j += JStr("BarCloses_M15",     m15C)                                            + ",";
   j += JStr("BarHighs_M15",      m15H)                                            + ",";
   j += JStr("BarLows_M15",       m15L)                                            + ",";
   j += JStr("BarTimes_M15",      m15T)                                            + ",";
   j += JStr("ATR14_M15",         DoubleToString(atr14_m15, digits))               + ",";
   j += JStr("BarHighs_D1",       d1H)                                             + ",";
   j += JStr("BarLows_D1",        d1L)                                             + ",";
   j += JStr("BarCloses_D1",      d1C)                                             + ",";
   j += JStr("BarTimes_D1",       d1T)                                             + ",";
   j += JStr("BarOpens_M5",      m5O)                                              + ",";
   j += JStr("BarCloses_M5",     m5C)                                              + ",";
   j += JStr("BarHighs_M5",      m5H)                                              + ",";
   j += JStr("BarLows_M5",       m5L)                                              + ",";
   j += JStr("BarTimes_M5",      m5T)                                              + ",";
   j += JStr("ATR14_M5",         DoubleToString(atr14_m5,  digits))               + ",";
   j += JStr("BarOpens_M1",      m1O)                                              + ",";
   j += JStr("BarCloses_M1",     m1C)                                              + ",";
   j += JStr("BarHighs_M1",      m1H)                                              + ",";
   j += JStr("BarLows_M1",       m1L)                                              + ",";
   j += JStr("BarTimes_M1",      m1T)                                              + ",";
   j += JStr("ATR14_M1",         DoubleToString(atr14_m1,  digits))               + ",";
   j += JStr("EMA8_M5",          DoubleToString(ema8_m5,   digits))               + ",";
   j += JStr("EMA21_M5",         DoubleToString(ema21_m5,  digits))               + ",";
   j += JStr("EMA50_M5",         DoubleToString(ema50_m5,  digits))               + ",";
   j += JStr("Trend_M5",         trend_m5)                                        + ",";
   j += JStr("Cross_M5",         cross_m5)                                        + ",";
   j += JStr("LastTick",          TimeToString(lastTick, TIME_DATE|TIME_SECONDS))     + ",";
   j += JStr("TickAgeSecs",       IntegerToString(tickAge))                          + ",";
   j += JStr("LastUpdate",        TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS)) + ",";
   j += JStr("WriteComplete",     "1");
   j += "}";
   return j;
}

// ---------------------------------------------------------------------------
// Account info builder — keys match account_info.txt
// ---------------------------------------------------------------------------

string BuildAccountJson()
{
   double marginLevel = (AccountEquity() > 0 && AccountMargin() > 0)
                       ? AccountEquity() / AccountMargin() * 100.0 : 0.0;
   string j = "{";
   j += JStr("type",          "account")                                  + ",";
   j += JStr("AccountNumber", IntegerToString(AccountNumber()))           + ",";
   j += JStr("AccountName",   AccountName())                              + ",";
   j += JStr("AccountServer", AccountServer())                            + ",";
   j += JStr("AccountCompany",AccountCompany())                           + ",";
   j += JStr("Currency",      AccountCurrency())                          + ",";
   j += JStr("Balance",       DoubleToString(AccountBalance(), 2))        + ",";
   j += JStr("Equity",        DoubleToString(AccountEquity(), 2))         + ",";
   j += JStr("Margin",        DoubleToString(AccountMargin(), 2))         + ",";
   j += JStr("FreeMargin",    DoubleToString(AccountFreeMargin(), 2))     + ",";
   j += JStr("MarginLevel",   DoubleToString(marginLevel, 2))             + ",";
   j += JStr("Leverage",      IntegerToString(AccountLeverage()))       + ",";
   j += JStr("PushDropped",   IntegerToString(g_pushDropped));
   j += "}";
   return j;
}

// ---------------------------------------------------------------------------
// Positions builder — arrays of positions + pending orders
// Keys match positions.txt / pending_orders.txt field names.
// ---------------------------------------------------------------------------

string BuildPositionsJson()
{
   // Market positions (OP_BUY / OP_SELL)
   string positions = "";
   bool first = true;
   for (int i = 0; i < OrdersTotal(); i++)
   {
      if (!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if (OrderType() > 1) continue;   // skip pending

      int digs = (int)MarketInfo(OrderSymbol(), MODE_DIGITS);
      string cur_price = DoubleToString(
         OrderType() == OP_BUY ? MarketInfo(OrderSymbol(), MODE_BID)
                               : MarketInfo(OrderSymbol(), MODE_ASK), digs);

      // Excursion high-water marks, accumulated at 100ms by UpdateExcursionTracking().
      // Empty strings when the ticket is not tracked (it opened after the last
      // timer pass) — the agent must read empty as UNKNOWN and fall back to its
      // own poll, never as zero.
      //
      // TrackedSince is the HONESTY field: an EA reattach or an MT4 restart
      // clears the arrays and tracking restarts from the CURRENT price, which
      // silently understates the excursion. Comparing it with OpenTime is how the
      // agent tells a measurement from a floor, so it is emitted at the SAME
      // MINUTE resolution as OpenTime (bare TimeToString) and `TrackedSince <=
      // OpenTime` is then a correct comparison needing NO tolerance.
      //
      // Second resolution was tried first and is WORSE, for a reason worth keeping:
      // it forces a +60s tolerance, and a tolerance errs toward FULL — an EA that
      // restarted 59s into a position would claim a measurement it does not have.
      // Truncating both to the minute errs the other way, toward EA_PARTIAL, on
      // roughly the 0.2% of trades whose first sample crosses a minute boundary.
      // A floor wrongly labelled a floor costs nothing; a floor wrongly labelled a
      // measurement corrupts every exit study that trusts it.
      int    trk       = TrackFind(OrderTicket());
      string max_price = (trk >= 0) ? DoubleToString(g_trkMax[trk], digs) : "";
      string min_price = (trk >= 0) ? DoubleToString(g_trkMin[trk], digs) : "";
      string trk_since = (trk >= 0) ? TimeToString(g_trkSince[trk]) : "";

      if (!first) positions += ",";
      first = false;
      positions += "{";
      positions += JStr("Ticket",       IntegerToString(OrderTicket()))          + ",";
      positions += JStr("Symbol",       OrderSymbol())                            + ",";
      positions += JStr("Type",         OrderType() == OP_BUY ? "BUY" : "SELL") + ",";
      positions += JStr("Lots",         DoubleToString(OrderLots(), 2))          + ",";
      positions += JStr("OpenPrice",    DoubleToString(OrderOpenPrice(), digs))  + ",";
      positions += JStr("CurrentPrice", cur_price)                               + ",";
      positions += JStr("StopLoss",     DoubleToString(OrderStopLoss(), digs))   + ",";
      positions += JStr("TakeProfit",   DoubleToString(OrderTakeProfit(), digs)) + ",";
      positions += JStr("Profit",       DoubleToString(OrderProfit(), 2))        + ",";
      positions += JStr("Commission",   DoubleToString(OrderCommission(), 2))    + ",";
      positions += JStr("Swap",         DoubleToString(OrderSwap(), 2))          + ",";
      positions += JStr("OpenTime",     TimeToString(OrderOpenTime()))           + ",";
      positions += JStr("MaxPrice",     max_price)                               + ",";
      positions += JStr("MinPrice",     min_price)                               + ",";
      positions += JStr("TrackedSince", trk_since)                               + ",";
      // TECH_DEBT #26. The agent's close/modify allowlist (scalper_guards guard 4)
      // has always enforced magic when the key is present and SKIPPED it when
      // absent -- so the check has been dormant since the guard shipped, because
      // this payload never carried it. Emitting it here ARMS that guard, and the
      // agent then refuses a position whose magic is not its own even when our
      // comment prefix and shadow map both say it is ours.
      positions += JStr("MagicNumber",  IntegerToString(OrderMagicNumber()))     + ",";
      positions += JStr("Comment",      OrderComment());
      positions += "}";
   }

   // Pending orders
   string pendings = "";
   first = true;
   for (int i = 0; i < OrdersTotal(); i++)
   {
      if (!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      int otype = OrderType();
      if (otype != OP_BUYLIMIT  && otype != OP_SELLLIMIT &&
          otype != OP_BUYSTOP   && otype != OP_SELLSTOP)
         continue;

      string type_str;
      if      (otype == OP_BUYLIMIT)  type_str = "BUY_LIMIT";
      else if (otype == OP_SELLLIMIT) type_str = "SELL_LIMIT";
      else if (otype == OP_BUYSTOP)   type_str = "BUY_STOP";
      else                             type_str = "SELL_STOP";

      int digs = (int)MarketInfo(OrderSymbol(), MODE_DIGITS);

      if (!first) pendings += ",";
      first = false;
      pendings += "{";
      pendings += JStr("Ticket",     IntegerToString(OrderTicket()))              + ",";
      pendings += JStr("Symbol",     OrderSymbol())                               + ",";
      pendings += JStr("Type",       type_str)                                    + ",";
      pendings += JStr("OpenPrice",  DoubleToString(OrderOpenPrice(), digs))      + ",";
      pendings += JStr("Lots",       DoubleToString(OrderLots(), 2))              + ",";
      pendings += JStr("StopLoss",   DoubleToString(OrderStopLoss(), digs))       + ",";
      pendings += JStr("TakeProfit", DoubleToString(OrderTakeProfit(), digs))     + ",";
      pendings += JStr("Comment",    OrderComment());
      pendings += "}";
   }

   string j = "{";
   j += JStr("type", "positions") + ",";
   j += "\"positions\":[" + positions + "],";
   j += "\"pending_orders\":[" + pendings + "]";
   j += "}";
   return j;
}

// ---------------------------------------------------------------------------
// REP command dispatcher
// ---------------------------------------------------------------------------

// Is the dead-man contract currently satisfied? See the HeartbeatTimeoutSec
// block above. False ONLY when the agent has proved it sends heartbeats and has
// then gone quiet for longer than the timeout -- so an un-armed consumer, or a
// timeout of 0, always reads fresh.
bool HeartbeatFresh()
{
   if (HeartbeatTimeoutSec <= 0) return true;   // disabled
   if (!g_hbArmed)               return true;   // this consumer never pings
   return HeartbeatAgeSecs() <= HeartbeatTimeoutSec;
}

// Seconds since the last ping on the ELAPSED clock (TECH_DEBT #39a). The
// original compared TimeCurrent(), which is the time of the last TICK on any
// symbol, so the window was measured in market activity rather than seconds
// and a quiet market kept a stale ping "fresh". GetTickCount() is milliseconds
// since boot; the unsigned subtraction survives its 49.7-day wrap.
int HeartbeatAgeSecs()
{
   uint elapsed = GetTickCount() - g_lastHeartbeatMs;
   return (int)(elapsed / 1000);
}

string ProcessCommand(string cmd)
{
   string action = ExtractJsonValue(cmd, "cmd");

   // Account identity (TECH_DEBT #39e, EA half). Every agent command carries
   // the account it believes it is talking to; a terminal re-logged into a
   // different account refuses everything except the ping, which reports the
   // real number so the agent's own check can see it. An absent field is an
   // older client and is not checked.
   string expAcct = ExtractJsonValue(cmd, "expected_account");
   if (action != "ping" && StringLen(expAcct) > 0 &&
       (int)StringToInteger(expAcct) != AccountNumber())
   {
      Print("ZMQ_Bridge: REFUSED ", action, " -- payload expects account ", expAcct,
            " but this terminal is logged into ", AccountNumber());
      return StringFormat(
         "{\"success\":false,\"error\":\"wrong account\",\"account\":%d,\"expected\":%d}",
         AccountNumber(), (int)StringToInteger(expAcct));
   }

   if (action == "ping")
   {
      // The heartbeat renewal, and the ONLY thing that arms the contract. Other
      // commands deliberately do NOT renew it: an order is exactly the message
      // that may have been sitting in a socket buffer, so letting it renew the
      // clock it is about to be judged against would make the check circular.
      if (!g_hbArmed)
         Print("ZMQ_Bridge: dead-man heartbeat ARMED (timeout ",
               HeartbeatTimeoutSec, "s) — new orders will be refused after that ",
               "long without a ping");
      g_hbArmed         = true;
      g_lastHeartbeatMs = GetTickCount();
      if (g_hbRefusing)
      {
         Print("ZMQ_Bridge: heartbeat restored — new orders accepted again");
         g_hbRefusing = false;
      }
      // The pong names the account so the agent's per-cycle identity check
      // (TECH_DEBT #39e) can read it even when the data feed is down.
      return StringFormat("{\"success\":true,\"type\":\"pong\",\"account\":%d}",
                          AccountNumber());
   }

   if (action == "place_order")
   {
      // NEW EXPOSURE ONLY. close/modify below are never gated: reducing or
      // protecting an existing position must work even when the channel is
      // suspect, and refusing those would be the one way this guard could cost
      // real money rather than a skipped trade.
      if (!HeartbeatFresh())
      {
         if (!g_hbRefusing)
         {
            Print("ZMQ_Bridge: DEAD-MAN TRIPPED — no heartbeat for ",
                  HeartbeatAgeSecs(), "s (limit ",
                  HeartbeatTimeoutSec, "s). Refusing new orders; close/modify ",
                  "still served.");
            g_hbRefusing = true;
         }
         return StringFormat(
            "{\"success\":false,\"error\":\"dead-man: no heartbeat for %ds (limit %ds)\"}",
            HeartbeatAgeSecs(), HeartbeatTimeoutSec);
      }
      return HandlePlaceOrder(cmd);
   }

   if (action == "close")
      return HandleClose(cmd);

   if (action == "modify")
      return HandleModify(cmd);

   if (action == "get_closed_trade")
      return HandleHistory(cmd);

   return StringFormat("{\"success\":false,\"error\":\"unknown cmd: %s\"}", action);
}

// ---------------------------------------------------------------------------
// Ownership (TECH_DEBT #39f). Until 2026-09-08 close and modify acted on ANY
// ticket OrderSelect returned, so every protection for a position this bridge
// did not open lived in the agent's `_may_touch` alone. The selected order must
// carry this EA's MagicNumber input; returns "" when it does, else the JSON
// error the handler returns as-is. Call immediately after a successful
// OrderSelect -- it reads the selected order.
// ---------------------------------------------------------------------------

string RefuseIfNotOwned(int ticket)
{
   if (OrderMagicNumber() == MagicNumber) return "";
   Print("ZMQ_Bridge: REFUSED ticket ", ticket, " -- magic ", OrderMagicNumber(),
         " is not this bridge's ", MagicNumber);
   return StringFormat(
      "{\"success\":false,\"ticket\":%d,\"error\":\"not owned\",\"magic\":%d,\"expected_magic\":%d}",
      ticket, OrderMagicNumber(), MagicNumber);
}

// ---------------------------------------------------------------------------
// Lot arithmetic (TECH_DEBT #38c). Shared by order placement and partial close.
// ---------------------------------------------------------------------------

// Tolerance for "is this lot on the broker grid". 1e-9 is far below any lot
// step a broker publishes (0.001 at the finest) and far above double noise.
#define LOT_EPS 1e-9

// Decimal places implied by the broker's lot step: 1.0 -> 0, 0.1 -> 1,
// 0.01 -> 2, 0.001 -> 3. Used so a reply never mis-states a lot through a
// hardcoded %.2f.
int LotDigits(double lotStep)
{
   if (lotStep <= 0)    return 2;
   if (lotStep >= 1.0)  return 0;
   if (lotStep >= 0.1)  return 1;
   if (lotStep >= 0.01) return 2;
   return 3;
}

// Floor `lots` onto the broker's step grid. The epsilon is the whole point:
// 0.57 / 0.01 is 56.999999999999993 in binary and a bare MathFloor drops a
// step. Never rounds UP, never raises to the minimum -- callers decide that.
double NormaliseLots(double lots, double lotStep)
{
   if (lotStep > 0) lots = MathFloor(lots / lotStep + LOT_EPS) * lotStep;
   return NormalizeDouble(lots, LotDigits(lotStep));
}

// ---------------------------------------------------------------------------
// Order placement — mirrors MCP_Ultimate.mq4's ExecuteOrderCommand()
// ---------------------------------------------------------------------------

string HandlePlaceOrder(string cmd)
{
   string symbol    = ExtractJsonValue(cmd, "symbol");
   string operation = ExtractJsonValue(cmd, "operation");
   double lots      = StringToDouble(ExtractJsonValue(cmd, "lots"));
   double price     = StringToDouble(ExtractJsonValue(cmd, "price"));
   double sl        = StringToDouble(ExtractJsonValue(cmd, "stop_loss"));
   double tp        = StringToDouble(ExtractJsonValue(cmd, "take_profit"));
   string comment   = ExtractJsonValue(cmd, "comment");
   int    expMins   = (int)StringToInteger(ExtractJsonValue(cmd, "expiry_minutes"));
   string slipStr   = ExtractJsonValue(cmd, "slippage");
   int    slippage  = StringLen(slipStr) > 0 ? (int)StringToInteger(slipStr) : 10;
   string magicStr  = ExtractJsonValue(cmd, "magic_number");
   int    magic     = StringLen(magicStr) > 0 ? (int)StringToInteger(magicStr) : MagicNumber;

   // Ownership (TECH_DEBT #39f): the magic an order is placed with must be
   // THIS bridge's input, never whatever the payload says. A client sending a
   // different magic is talking to the wrong bridge (the primary and manual
   // agents differ by magic AND port), and an order tagged with a foreign magic
   // could never be closed through this EA again once HandleClose checks it.
   if (StringLen(magicStr) > 0 && magic != MagicNumber)
   {
      Print("ZMQ_Bridge: REFUSED ", operation, " ", symbol, " -- payload magic ", magic,
            " is not this bridge's ", MagicNumber);
      return StringFormat(
         "{\"success\":false,\"error\":\"magic mismatch\",\"magic\":%d,\"expected_magic\":%d}",
         magic, MagicNumber);
   }

   // Per-order deadline (TECH_DEBT #39a). ZMQ keeps accepting messages while
   // this thread is stalled, so an order whose reply already timed out on the
   // agent can sit in the inbound queue behind the agent's pings; when the
   // drain resumes the pings renew the dead-man FIRST and the order then
   // executes, minutes stale, on a quote the agent abandoned. The heartbeat
   // cannot see that -- the message renewing the clock precedes the order in
   // the same queue -- so each order carries its own deadline. TimeGMT() and
   // the agent's time.time() read the same box clock. Absent fields = older
   // client, no check.
   string sentStr = ExtractJsonValue(cmd, "sent_at_utc");
   string ageStr  = ExtractJsonValue(cmd, "max_age_secs");
   if (StringLen(sentStr) > 0 && StringLen(ageStr) > 0)
   {
      long sentAt = StringToInteger(sentStr);
      long maxAge = StringToInteger(ageStr);
      if (sentAt > 0 && maxAge > 0)
      {
         long age = (long)TimeGMT() - sentAt;
         if (age > maxAge)
         {
            Print("ZMQ_Bridge: REFUSED ", operation, " ", symbol, " -- order is ", age,
                  "s old (limit ", maxAge, "s); it sat in the queue past its deadline");
            return StringFormat(
               "{\"success\":false,\"error\":\"order expired\",\"age_secs\":%d,"
               "\"max_age_secs\":%d,\"symbol\":\"%s\",\"operation\":\"%s\"}",
               (int)age, (int)maxAge, symbol, operation);
         }
      }
   }

   if (!IsTradeAllowed())
      return "{\"success\":false,\"error\":\"AutoTrading disabled\"}";

   RefreshRates();

   int   orderType  = -1;
   color arrowColor = clrNONE;
   if      (operation == "BUY")        { orderType = OP_BUY;       price = MarketInfo(symbol, MODE_ASK); arrowColor = clrBlue; }
   else if (operation == "SELL")       { orderType = OP_SELL;      price = MarketInfo(symbol, MODE_BID); arrowColor = clrRed;  }
   else if (operation == "BUY_LIMIT")  { orderType = OP_BUYLIMIT;  arrowColor = clrBlue; }
   else if (operation == "SELL_LIMIT") { orderType = OP_SELLLIMIT; arrowColor = clrRed;  }
   else if (operation == "BUY_STOP")   { orderType = OP_BUYSTOP;   arrowColor = clrBlue; }
   else if (operation == "SELL_STOP")  { orderType = OP_SELLSTOP;  arrowColor = clrRed;  }
   else return StringFormat("{\"success\":false,\"error\":\"invalid operation: %s\"}", operation);

   // Normalise lot size to broker constraints (rewritten 2026-09-08, TECH_DEBT
   // #38c). Two defects lived here. (1) `MathFloor(lots / lotStep)` floors the
   // binary representation, so 0.57/0.01 = 56.999... became 0.56 and GER40's
   // 0.3/0.1 = 2.999... became 0.2 lots -- a 33% under-size. The epsilon fixes
   // that. (2) `MathMax(minLot, ...)` silently RAISED a below-minimum request to
   // the broker minimum, up to 5x the risk the agent sized -- the GER40 near-miss
   // of 2026-08-29, latent for every future symbol. A below-minimum request is
   // now REFUSED; the agent decides, never this file. Clamping DOWN to maxLot is
   // kept: a smaller position than requested is the safe direction, and the
   // reply carries the lots actually sent so the agent can see the difference.
   double lotStep = MarketInfo(symbol, MODE_LOTSTEP);
   double minLot  = MarketInfo(symbol, MODE_MINLOT);
   double maxLot  = MarketInfo(symbol, MODE_MAXLOT);
   double reqLots = lots;
   lots = NormaliseLots(lots, lotStep);
   if (lots <= 0 || lots < minLot - LOT_EPS)
   {
      Print("ZMQ_Bridge: REFUSED ", operation, " ", symbol, " -- requested ",
            DoubleToString(reqLots, 3), " lots normalises to ",
            DoubleToString(lots, LotDigits(lotStep)), ", below broker minimum ",
            DoubleToString(minLot, LotDigits(lotStep)));
      return StringFormat(
         "{\"success\":false,\"error\":\"lots below min\",\"requested_lots\":%s,"
         "\"normalised_lots\":%s,\"min_lot\":%s,\"symbol\":\"%s\",\"operation\":\"%s\"}",
         DoubleToString(reqLots, 3), DoubleToString(lots, LotDigits(lotStep)),
         DoubleToString(minLot, LotDigits(lotStep)), symbol, operation);
   }
   if (maxLot > 0 && lots > maxLot + LOT_EPS)
   {
      Print("ZMQ_Bridge: clamped ", symbol, " lots ", DoubleToString(lots, 3),
            " DOWN to broker maximum ", DoubleToString(maxLot, 3));
      lots = NormaliseLots(maxLot, lotStep);
   }

   // Idempotency — suppress duplicate if comment+magic matches an existing order
   for (int k = 0; k < OrdersTotal(); k++)
   {
      if (!OrderSelect(k, SELECT_BY_POS, MODE_TRADES)) continue;
      if (OrderSymbol() == symbol &&
          OrderMagicNumber() == magic &&
          StringLen(comment) > 0 &&
          StringFind(OrderComment(), comment) >= 0)
         return StringFormat(
            "{\"success\":true,\"ticket\":%d,\"duplicate\":true,\"symbol\":\"%s\"}",
            OrderTicket(), symbol);
   }

   datetime expiry = (expMins > 0) ? TimeCurrent() + expMins * 60 : 0;
   int ticket = OrderSend(symbol, orderType, lots, price, slippage, sl, tp,
                          comment, magic, expiry, arrowColor);
   if (ticket > 0)
   {
      // Return the ACTUAL fill (OrderOpenPrice) as open_price so the agent can
      // measure true slippage vs the requested price (Fix F). Falls back to the
      // requested price if the ticket can't be selected.
      double fillPrice = price;
      if (OrderSelect(ticket, SELECT_BY_TICKET))
         fillPrice = OrderOpenPrice();
      // `lots` is what was SENT, after normalisation; `requested_lots` is what
      // the agent asked for. They differ only by flooring to the step (or a
      // maxLot clamp) now that a below-minimum request is refused above. The
      // agent adopts `lots` into its shadow meta and alerts when they differ.
      // Post-fill bid/ask (item d): the pre-order quote the agent re-reads just
      // before OrderSend is NOT the market at the moment this fill happened --
      // spread_at_fill duplicated spread_at_signal 143/143 times since
      // 2026-08-28 because it was that same stale re-read. RefreshRates() here,
      // AFTER OrderSend, gives the agent a real fill-time spread instead.
      RefreshRates();
      double fillBid = MarketInfo(symbol, MODE_BID);
      double fillAsk = MarketInfo(symbol, MODE_ASK);
      Print("ZMQ_Bridge: order placed ticket=", ticket, " ", operation, " ", symbol,
            " lots=", DoubleToString(lots, LotDigits(lotStep)));
      return StringFormat(
         "{\"success\":true,\"ticket\":%d,\"symbol\":\"%s\",\"operation\":\"%s\","
         "\"lots\":%s,\"requested_lots\":%s,\"price\":%.5f,\"open_price\":%.5f,"
         "\"bid\":%.5f,\"ask\":%.5f}",
         ticket, symbol, operation, DoubleToString(lots, LotDigits(lotStep)),
         DoubleToString(reqLots, 3), price, fillPrice, fillBid, fillAsk);
   }

   int err = GetLastError();
   Print("ZMQ_Bridge: OrderSend failed error=", err, " ", operation, " ", symbol);
   return StringFormat(
      "{\"success\":false,\"error\":%d,\"description\":\"OrderSend failed\","
      "\"symbol\":\"%s\",\"operation\":\"%s\"}",
      err, symbol, operation);
}

// ---------------------------------------------------------------------------
// Closed-trade history lookup — realised P&L (price + commission + swap) by
// ticket. Lets the Python agent record broker truth instead of last floating
// P&L. Returns success:false if the ticket is not in this terminal's history.
// ---------------------------------------------------------------------------

string HandleHistory(string cmd)
{
   int ticket = (int)StringToInteger(ExtractJsonValue(cmd, "ticket"));
   if (!OrderSelect(ticket, SELECT_BY_TICKET, MODE_HISTORY))
      return StringFormat(
         "{\"success\":false,\"error\":\"ticket %d not in history\"}", ticket);

   // SELECT_BY_TICKET IGNORES THE POOL ARGUMENT (documented MQL4 behaviour):
   // an OPEN position is selected here just as readily as a closed one, and
   // its OrderClosePrice()/OrderProfit() are the CURRENT floating values. Until
   // 2026-09-08 that let the agent record a still-open position as a closed
   // trade at its floating P&L whenever one positions push omitted the ticket
   // (TECH_DEBT #39d, superseding the #38b remedy). Only a non-zero close time
   // is proof of a close.
   if (OrderCloseTime() == 0)
      return StringFormat(
         "{\"success\":false,\"error\":\"ticket %d still open\",\"open\":true}", ticket);

   return StringFormat(
      "{\"success\":true,\"ticket\":%d,\"profit\":%.2f,\"commission\":%.2f,"
      "\"swap\":%.2f,\"open_price\":%.5f,\"close_price\":%.5f,\"lots\":%.2f,"
      "\"comment\":\"%s\",\"close_time\":\"%s\"}",
      OrderTicket(), OrderProfit(), OrderCommission(), OrderSwap(),
      OrderOpenPrice(), OrderClosePrice(), OrderLots(),
      OrderComment(), TimeToString(OrderCloseTime(), TIME_DATE | TIME_SECONDS));
}

// ---------------------------------------------------------------------------
// Position close / pending delete — mirrors ExecuteCloseCommand()
// ---------------------------------------------------------------------------

string HandleClose(string cmd)
{
   int    ticket   = (int)StringToInteger(ExtractJsonValue(cmd, "ticket"));
   double reqLots  = StringToDouble(ExtractJsonValue(cmd, "lots"));   // 0 = full close

   if (!OrderSelect(ticket, SELECT_BY_TICKET))
      return StringFormat("{\"success\":false,\"ticket\":%d,\"error\":\"not found\"}", ticket);
   string owned = RefuseIfNotOwned(ticket);
   if (StringLen(owned) > 0) return owned;

   double closePrice = 0;
   double closeLots  = OrderLots();

   // Partial close: honour requested lot size if < full position. Same two
   // fixes as HandlePlaceOrder (TECH_DEBT #38c): epsilon floor, and a partial
   // that normalises below the broker minimum is REFUSED rather than silently
   // raised -- the agent asked to close a specific amount and must learn it
   // cannot, not find a larger slice gone.
   if (reqLots > 0 && reqLots < OrderLots())
   {
      double lotStep = MarketInfo(OrderSymbol(), MODE_LOTSTEP);
      double minLot  = MarketInfo(OrderSymbol(), MODE_MINLOT);
      closeLots = NormaliseLots(reqLots, lotStep);
      if (closeLots <= 0 || closeLots < minLot - LOT_EPS)
         return StringFormat(
            "{\"success\":false,\"ticket\":%d,\"error\":\"partial lots below min\","
            "\"requested_lots\":%s,\"normalised_lots\":%s,\"min_lot\":%s}",
            ticket, DoubleToString(reqLots, 3),
            DoubleToString(closeLots, LotDigits(lotStep)),
            DoubleToString(minLot, LotDigits(lotStep)));
   }

   bool result = false;
   if (OrderType() == OP_BUY)
   {
      closePrice = MarketInfo(OrderSymbol(), MODE_BID);
      result = OrderClose(ticket, closeLots, closePrice, 3, clrRed);
   }
   else if (OrderType() == OP_SELL)
   {
      closePrice = MarketInfo(OrderSymbol(), MODE_ASK);
      result = OrderClose(ticket, closeLots, closePrice, 3, clrBlue);
   }
   else
      result = OrderDelete(ticket, clrNONE);   // pending order

   if (result)
      return StringFormat("{\"success\":true,\"ticket\":%d,\"close_price\":%.5f}",
                          ticket, closePrice);

   return StringFormat("{\"success\":false,\"ticket\":%d,\"error\":%d}",
                       ticket, GetLastError());
}

// ---------------------------------------------------------------------------
// Position modify (trailing SL / TP) — mirrors ExecuteModifyCommand()
// ---------------------------------------------------------------------------

string HandleModify(string cmd)
{
   int    ticket = (int)StringToInteger(ExtractJsonValue(cmd, "ticket"));
   double sl     = StringToDouble(ExtractJsonValue(cmd, "stop_loss"));
   double tp     = StringToDouble(ExtractJsonValue(cmd, "take_profit"));

   if (!OrderSelect(ticket, SELECT_BY_TICKET))
      return StringFormat("{\"success\":false,\"ticket\":%d,\"error\":\"not found\"}", ticket);
   string owned = RefuseIfNotOwned(ticket);
   if (StringLen(owned) > 0) return owned;

   bool ok = OrderModify(ticket, OrderOpenPrice(), sl, tp, 0, clrNONE);
   if (ok)
      return StringFormat("{\"success\":true,\"ticket\":%d,\"sl\":%.5f,\"tp\":%.5f}",
                          ticket, sl, tp);

   return StringFormat("{\"success\":false,\"ticket\":%d,\"error\":%d}",
                       ticket, GetLastError());
}

// ---------------------------------------------------------------------------
// JSON value extractor — handles quoted strings and bare numbers/booleans
// ---------------------------------------------------------------------------

string ExtractJsonValue(string json, string key)
{
   string searchKey = "\"" + key + "\":";
   int startPos = StringFind(json, searchKey);
   if (startPos < 0) return "";

   startPos += StringLen(searchKey);

   // Skip optional whitespace
   while (startPos < StringLen(json) && StringGetChar(json, startPos) == ' ')
      startPos++;

   int endPos = startPos;

   if (startPos < StringLen(json) && StringGetChar(json, startPos) == '"')
   {
      // Quoted string value
      startPos++;
      endPos = startPos;
      while (endPos < StringLen(json) && StringGetChar(json, endPos) != '"')
         endPos++;
   }
   else
   {
      // Bare value (number / boolean) — stop at comma or closing brace
      while (endPos < StringLen(json))
      {
         ushort c = StringGetChar(json, endPos);
         if (c == ',' || c == '}') break;
         endPos++;
      }
   }

   return StringSubstr(json, startPos, endPos - startPos);
}
