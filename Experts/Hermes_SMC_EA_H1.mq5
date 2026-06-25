//+------------------------------------------------------------------+
//|                                            Hermes_SMC_EA_H1.mq5  |
//|                    Multi-Symbol ICT/SMC EA (H1 Breakout Variant)  |
//|                          Trades AUDJPY & EURJPY                   |
//+------------------------------------------------------------------+
#property copyright "Hermes"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\SymbolInfo.mqh>

//+------------------------------------------------------------------+
//| INPUT PARAMETERS                                                  |
//+------------------------------------------------------------------+

input group "=== Symbol & Execution ==="
input string   InpSymbol1          = "AUDJPY";
input string   InpSymbol2          = "EURJPY";
input bool     InpMultiSymbol      = true;         // Trade both symbols from one chart
input double   InpBaseLotSize      = 0.02;         // Starting lot size
input double   InpScaleLotSize     = 0.01;         // Scale-in lot size
input int      InpMagicNumber      = 20250619;     // EA magic number

input group "=== Time Window (CAT = UTC+2) ==="
input int      InpCATOffsetHours   = 2;            // CAT offset from UTC (CAT=UTC+2)
input int      InpBrokerUTCOffset  = 2;            // Broker server UTC offset (e.g. 2 for EET, 3 for EET+DST)
input int      InpStartHour        = 14;           // Session start hour (CAT)
input int      InpStartMinute      = 30;           // Session start minute (CAT)
input int      InpEndHour          = 18;           // Session end hour (CAT)
input int      InpEndMinute        = 0;            // Session end minute (CAT)
input bool     InpCloseAtCutoff    = true;         // Close all positions at session end

input group "=== Higher Timeframe Analysis ==="
input int      InpH4_MA_Period     = 20;           // H4 EMA period for trend
input int      InpH4_Lookback      = 10;           // H4 candles to scan for structure
input int      InpDaily_Lookback   = 3;            // Daily candles for liquidity sweep detection

input group "=== Risk Management ==="
input double   InpScaleProfitUSD   = 5.00;         // USD profit to trigger scale-in
input double   InpDrawdownPct      = 35.0;         // Max drawdown % from peak floating profit
input double   InpStopLossPips     = 30.0;         // Default SL in pips
input double   InpTakeProfitPips   = 60.0;         // Default TP in pips

//+------------------------------------------------------------------+
//| ENUMERATIONS                                                      |
//+------------------------------------------------------------------+
enum ENUM_BIAS { BIAS_BULLISH, BIAS_BEARISH, BIAS_NEUTRAL };

enum ENUM_ENTRY_STATE
{
   STATE_WAIT_M15_BREAKOUT,
   STATE_WAIT_M15_CLOSE,
   STATE_WAIT_M5_RETEST,
   STATE_DONE
};

//+------------------------------------------------------------------+
//| FVG STRUCTURE                                                     |
//+------------------------------------------------------------------+
struct FVG
{
   double         high;
   double         low;
   datetime       time;
   bool           bullish;
   bool           mitigated;
};

//+------------------------------------------------------------------+
//| PER-SYMBOL TRADING STATE                                          |
//+------------------------------------------------------------------+
struct SymbolState
{
   string         symbol;
   ENUM_BIAS      h4Bias;
   ENUM_ENTRY_STATE entryState;
   double         breakoutLevel;
   bool           breakoutIsBuy;
   double         prevH1High;
   double         prevH1Low;
   FVG            h4FVGs[];
   double         keyResistance[];
   double         keySupport[];
   bool           liquiditySweepDetected;
   bool           tradePlacedToday;
   bool           scaledInToday;
   double         peakFloatingProfit;
   datetime       lastTradeDate;
};

//+------------------------------------------------------------------+
//| GLOBALS                                                           |
//+------------------------------------------------------------------+
CTrade         Trade;
CPositionInfo  PosInfo;
CSymbolInfo    SymInfo;

SymbolState    g_states[];
int            g_stateCount = 0;

//+------------------------------------------------------------------+
//| INITIALIZATION                                                    |
//+------------------------------------------------------------------+
int OnInit()
{
   Trade.SetExpertMagicNumber(InpMagicNumber);
   Trade.SetDeviationInPoints(10);
   Trade.SetTypeFilling(ORDER_FILLING_IOC);

   if(InpMultiSymbol)
   {
      g_stateCount = 2;
      ArrayResize(g_states, 2);
      InitSymbolState(g_states[0], InpSymbol1);
      InitSymbolState(g_states[1], InpSymbol2);
   }
   else
   {
      g_stateCount = 1;
      ArrayResize(g_states, 1);
      InitSymbolState(g_states[0], _Symbol);
   }

   for(int i = 0; i < g_stateCount; i++)
   {
      if(!SymbolSelect(g_states[i].symbol, true))
      {
         PrintFormat("ERROR: Cannot select symbol %s in Market Watch", g_states[i].symbol);
         return INIT_FAILED;
      }
   }

   PrintFormat("Hermes SMC EA (H1 Breakout) initialized. Symbols: %s%s",
               g_states[0].symbol,
               g_stateCount > 1 ? ", " + g_states[1].symbol : "");

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
void InitSymbolState(SymbolState &state, string sym)
{
   state.symbol                  = sym;
   state.h4Bias                  = BIAS_NEUTRAL;
   state.entryState              = STATE_WAIT_M15_BREAKOUT;
   state.breakoutLevel           = 0;
   state.breakoutIsBuy           = false;
   state.prevH1High              = 0;
   state.prevH1Low               = 0;
   state.liquiditySweepDetected  = false;
   state.tradePlacedToday        = false;
   state.scaledInToday           = false;
   state.peakFloatingProfit      = 0;
   state.lastTradeDate           = 0;
   ArrayResize(state.h4FVGs, 0);
   ArrayResize(state.keyResistance, 0);
   ArrayResize(state.keySupport, 0);
}

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   PrintFormat("Hermes SMC EA (H1 Breakout) removed. Reason: %d", reason);
}

//+------------------------------------------------------------------+
//| MAIN TICK HANDLER                                                 |
//+------------------------------------------------------------------+
void OnTick()
{
   for(int i = 0; i < g_stateCount; i++)
   {
      ProcessSymbol(g_states[i]);
   }
}

//+------------------------------------------------------------------+
void ProcessSymbol(SymbolState &state)
{
   ResetDailyState(state);

   datetime serverNow = TimeCurrent();
   bool inWindow = TimeWindowCheck(serverNow);

   if(InpCloseAtCutoff && PastCutoff(serverNow))
   {
      CloseAllPositions(state.symbol);
   }

   ManageRisk(state);

   if(!inWindow)
   {
      if(state.entryState != STATE_WAIT_M15_BREAKOUT && state.entryState != STATE_DONE)
         state.entryState = STATE_WAIT_M15_BREAKOUT;
      return;
   }

   if(state.h4Bias == BIAS_NEUTRAL || IsNewH4Bar(state.symbol))
   {
      state.h4Bias = DirectionalBias(state);
      FindLevels(state);
      DetectLiquiditySweep(state);
   }

   if(state.prevH1High == 0 || IsNewH1Bar(state.symbol))
   {
      UpdateH1BreakoutLevels(state);
   }

   if(state.h4Bias == BIAS_NEUTRAL)
      return;

   if(!state.liquiditySweepDetected)
      return;

   if(state.tradePlacedToday)
   {
      ScaleInCheck(state);
      return;
   }

   CheckBreakout(state);
}

//+------------------------------------------------------------------+
//| TIME WINDOW FUNCTIONS                                             |
//+------------------------------------------------------------------+
bool TimeWindowCheck(datetime serverTime)
{
   int brokerToCAT = InpCATOffsetHours - InpBrokerUTCOffset;

   MqlDateTime dt;
   TimeToStruct(serverTime, dt);

   int catMinutes = (dt.hour + brokerToCAT) * 60 + dt.min;
   int startMinutes = InpStartHour * 60 + InpStartMinute;
   int endMinutes   = InpEndHour * 60 + InpEndMinute;

   if(catMinutes < 0) catMinutes += 1440;
   if(catMinutes >= 1440) catMinutes -= 1440;

   return (catMinutes >= startMinutes && catMinutes < endMinutes);
}

//+------------------------------------------------------------------+
bool PastCutoff(datetime serverTime)
{
   int brokerToCAT = InpCATOffsetHours - InpBrokerUTCOffset;

   MqlDateTime dt;
   TimeToStruct(serverTime, dt);

   int catMinutes = (dt.hour + brokerToCAT) * 60 + dt.min;
   int endMinutes = InpEndHour * 60 + InpEndMinute;

   if(catMinutes < 0) catMinutes += 1440;
   if(catMinutes >= 1440) catMinutes -= 1440;

   return (catMinutes >= endMinutes);
}

//+------------------------------------------------------------------+
//| DAILY STATE RESET                                                 |
//+------------------------------------------------------------------+
void ResetDailyState(SymbolState &state)
{
   MqlDateTime now;
   TimeToStruct(TimeCurrent(), now);
   datetime today = StringToTime(StringFormat("%04d.%02d.%02d", now.year, now.mon, now.day));

   if(state.lastTradeDate != today)
   {
      state.tradePlacedToday        = false;
      state.scaledInToday           = false;
      state.peakFloatingProfit      = 0;
      state.entryState              = STATE_WAIT_M15_BREAKOUT;
      state.breakoutLevel           = 0;
      state.h4Bias                  = BIAS_NEUTRAL;
      state.prevH1High              = 0;
      state.prevH1Low               = 0;
      state.liquiditySweepDetected  = false;
      state.lastTradeDate           = today;
   }
}

//+------------------------------------------------------------------+
//| DIRECTIONAL BIAS (H4 + Daily)                                    |
//+------------------------------------------------------------------+
ENUM_BIAS DirectionalBias(SymbolState &state)
{
   double h4Close[], h4High[], h4Low[], h4Open[];
   double emaBuffer[];

   int copied = CopyClose(state.symbol, PERIOD_H4, 1, InpH4_Lookback, h4Close);
   if(copied < InpH4_Lookback) return BIAS_NEUTRAL;

   CopyHigh(state.symbol, PERIOD_H4, 1, InpH4_Lookback, h4High);
   CopyLow(state.symbol, PERIOD_H4, 1, InpH4_Lookback, h4Low);
   CopyOpen(state.symbol, PERIOD_H4, 1, InpH4_Lookback, h4Open);

   int emaHandle = iMA(state.symbol, PERIOD_H4, InpH4_MA_Period, 0, MODE_EMA, PRICE_CLOSE);
   if(emaHandle == INVALID_HANDLE) return BIAS_NEUTRAL;

   ArrayResize(emaBuffer, 3);
   if(CopyBuffer(emaHandle, 0, 1, 3, emaBuffer) < 3)
   {
      IndicatorRelease(emaHandle);
      return BIAS_NEUTRAL;
   }
   IndicatorRelease(emaHandle);

   bool priceAboveEMA = h4Close[copied - 1] > emaBuffer[2];
   bool emaRising     = emaBuffer[2] > emaBuffer[0];

   bool msbBullish = false;
   bool msbBearish = false;

   for(int i = 2; i < copied; i++)
   {
      if(h4High[i] > h4High[i-1] && h4Low[i] > h4Low[i-2])
         msbBullish = true;
      if(h4Low[i] < h4Low[i-1] && h4High[i] < h4High[i-2])
         msbBearish = true;
   }

   if(priceAboveEMA && emaRising && msbBullish)
      return BIAS_BULLISH;
   if(!priceAboveEMA && !emaRising && msbBearish)
      return BIAS_BEARISH;

   if(priceAboveEMA && msbBullish)  return BIAS_BULLISH;
   if(!priceAboveEMA && msbBearish) return BIAS_BEARISH;

   return BIAS_NEUTRAL;
}

//+------------------------------------------------------------------+
//| FETCH PREVIOUS H1 CANDLE HIGH/LOW FOR BREAKOUT LEVELS            |
//+------------------------------------------------------------------+
void UpdateH1BreakoutLevels(SymbolState &state)
{
   double h1High[], h1Low[];

   if(CopyHigh(state.symbol, PERIOD_H1, 1, 1, h1High) < 1) return;
   if(CopyLow(state.symbol, PERIOD_H1, 1, 1, h1Low) < 1) return;

   state.prevH1High = h1High[0];
   state.prevH1Low  = h1Low[0];
}

//+------------------------------------------------------------------+
//| FIND KEY LEVELS & FVGs (H4)                                      |
//+------------------------------------------------------------------+
void FindLevels(SymbolState &state)
{
   ArrayResize(state.keyResistance, 0);
   ArrayResize(state.keySupport, 0);
   ArrayResize(state.h4FVGs, 0);

   double h4High[], h4Low[], h4Open[], h4Close[];
   int bars = InpH4_Lookback + 5;

   if(CopyHigh(state.symbol, PERIOD_H4, 1, bars, h4High) < bars) return;
   if(CopyLow(state.symbol, PERIOD_H4, 1, bars, h4Low) < bars) return;
   if(CopyOpen(state.symbol, PERIOD_H4, 1, bars, h4Open) < bars) return;
   if(CopyClose(state.symbol, PERIOD_H4, 1, bars, h4Close) < bars) return;

   datetime h4Time[];
   if(CopyTime(state.symbol, PERIOD_H4, 1, bars, h4Time) < bars) return;

   double currentBid = SymbolInfoDouble(state.symbol, SYMBOL_BID);

   // Swing highs and lows as key levels
   for(int i = 1; i < bars - 1; i++)
   {
      if(h4High[i] > h4High[i-1] && h4High[i] > h4High[i+1])
      {
         int sz = ArraySize(state.keyResistance);
         ArrayResize(state.keyResistance, sz + 1);
         state.keyResistance[sz] = h4High[i];
      }
      if(h4Low[i] < h4Low[i-1] && h4Low[i] < h4Low[i+1])
      {
         int sz = ArraySize(state.keySupport);
         ArrayResize(state.keySupport, sz + 1);
         state.keySupport[sz] = h4Low[i];
      }
   }

   // H4 Fair Value Gaps
   for(int i = 2; i < bars; i++)
   {
      // Bullish FVG: candle[i] low > candle[i-2] high
      if(h4Low[i] > h4High[i-2])
      {
         FVG fvg;
         fvg.high      = h4Low[i];
         fvg.low       = h4High[i-2];
         fvg.time      = h4Time[i-1];
         fvg.bullish   = true;
         fvg.mitigated = (currentBid <= fvg.high && currentBid >= fvg.low);

         if(!fvg.mitigated)
         {
            int sz = ArraySize(state.h4FVGs);
            ArrayResize(state.h4FVGs, sz + 1);
            state.h4FVGs[sz] = fvg;
         }
      }
      // Bearish FVG: candle[i] high < candle[i-2] low
      if(h4High[i] < h4Low[i-2])
      {
         FVG fvg;
         fvg.high      = h4Low[i-2];
         fvg.low       = h4High[i];
         fvg.time      = h4Time[i-1];
         fvg.bullish   = false;
         fvg.mitigated = (currentBid <= fvg.high && currentBid >= fvg.low);

         if(!fvg.mitigated)
         {
            int sz = ArraySize(state.h4FVGs);
            ArrayResize(state.h4FVGs, sz + 1);
            state.h4FVGs[sz] = fvg;
         }
      }
   }

   PrintFormat("[%s] Levels found: %d resistance, %d support, %d unmitigated FVGs",
               state.symbol,
               ArraySize(state.keyResistance),
               ArraySize(state.keySupport),
               ArraySize(state.h4FVGs));
}

//+------------------------------------------------------------------+
//| DETECT DAILY LIQUIDITY SWEEP                                     |
//+------------------------------------------------------------------+
void DetectLiquiditySweep(SymbolState &state)
{
   state.liquiditySweepDetected = false;

   double dHigh[], dLow[];
   if(CopyHigh(state.symbol, PERIOD_D1, 1, InpDaily_Lookback, dHigh) < InpDaily_Lookback) return;
   if(CopyLow(state.symbol, PERIOD_D1, 1, InpDaily_Lookback, dLow) < InpDaily_Lookback) return;

   double todayHigh[], todayLow[];
   if(CopyHigh(state.symbol, PERIOD_D1, 0, 1, todayHigh) < 1) return;
   if(CopyLow(state.symbol, PERIOD_D1, 0, 1, todayLow) < 1) return;

   double prevDayHigh = dHigh[InpDaily_Lookback - 1];
   double prevDayLow  = dLow[InpDaily_Lookback - 1];

   // Bullish sweep: today's low went below previous day's low then recovered
   if(state.h4Bias == BIAS_BULLISH)
   {
      double currentBid = SymbolInfoDouble(state.symbol, SYMBOL_BID);
      if(todayLow[0] < prevDayLow && currentBid > prevDayLow)
      {
         state.liquiditySweepDetected = true;
         PrintFormat("[%s] Bullish liquidity sweep detected: swept %.5f, price recovered to %.5f",
                     state.symbol, prevDayLow, currentBid);
      }
   }

   // Bearish sweep: today's high went above previous day's high then rejected
   if(state.h4Bias == BIAS_BEARISH)
   {
      double currentAsk = SymbolInfoDouble(state.symbol, SYMBOL_ASK);
      if(todayHigh[0] > prevDayHigh && currentAsk < prevDayHigh)
      {
         state.liquiditySweepDetected = true;
         PrintFormat("[%s] Bearish liquidity sweep detected: swept %.5f, price rejected to %.5f",
                     state.symbol, prevDayHigh, currentAsk);
      }
   }
}

//+------------------------------------------------------------------+
//| ENTRY SEQUENCE: M15 BREAKOUT -> M5 RETEST                       |
//+------------------------------------------------------------------+
void CheckBreakout(SymbolState &state)
{
   switch(state.entryState)
   {
      case STATE_WAIT_M15_BREAKOUT:
         CheckM15Breakout(state);
         break;
      case STATE_WAIT_M15_CLOSE:
         CheckM15Close(state);
         break;
      case STATE_WAIT_M5_RETEST:
         CheckM5Retest(state);
         break;
      case STATE_DONE:
         break;
   }
}

//+------------------------------------------------------------------+
// Step 1: Live tick breaks past previous H1 high/low on M15
//+------------------------------------------------------------------+
void CheckM15Breakout(SymbolState &state)
{
   if(state.prevH1High == 0 || state.prevH1Low == 0) return;

   double bid = SymbolInfoDouble(state.symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(state.symbol, SYMBOL_ASK);

   if(state.h4Bias == BIAS_BULLISH && ask > state.prevH1High)
   {
      state.breakoutLevel = state.prevH1High;
      state.breakoutIsBuy = true;
      state.entryState    = STATE_WAIT_M15_CLOSE;
      PrintFormat("[%s] M15 bullish breakout tick above H1 high %.5f", state.symbol, state.prevH1High);
   }
   else if(state.h4Bias == BIAS_BEARISH && bid < state.prevH1Low)
   {
      state.breakoutLevel = state.prevH1Low;
      state.breakoutIsBuy = false;
      state.entryState    = STATE_WAIT_M15_CLOSE;
      PrintFormat("[%s] M15 bearish breakout tick below H1 low %.5f", state.symbol, state.prevH1Low);
   }
}

//+------------------------------------------------------------------+
// Step 2: M15 candle closes confirming the breakout
//+------------------------------------------------------------------+
void CheckM15Close(SymbolState &state)
{
   double m15Close[];
   if(CopyClose(state.symbol, PERIOD_M15, 1, 1, m15Close) < 1) return;

   bool confirmed = false;

   if(state.breakoutIsBuy && m15Close[0] > state.breakoutLevel)
      confirmed = true;
   if(!state.breakoutIsBuy && m15Close[0] < state.breakoutLevel)
      confirmed = true;

   if(confirmed)
   {
      state.entryState = STATE_WAIT_M5_RETEST;
      PrintFormat("[%s] M15 breakout confirmed with close at %.5f (level: %.5f)",
                  state.symbol, m15Close[0], state.breakoutLevel);
   }
   else
   {
      // Check if breakout was invalidated
      double m15High[], m15Low[];
      CopyHigh(state.symbol, PERIOD_M15, 1, 1, m15High);
      CopyLow(state.symbol, PERIOD_M15, 1, 1, m15Low);

      if(state.breakoutIsBuy && m15Low[0] < state.breakoutLevel)
      {
         state.entryState = STATE_WAIT_M15_BREAKOUT;
         PrintFormat("[%s] Bullish breakout invalidated", state.symbol);
      }
      if(!state.breakoutIsBuy && m15High[0] > state.breakoutLevel)
      {
         state.entryState = STATE_WAIT_M15_BREAKOUT;
         PrintFormat("[%s] Bearish breakout invalidated", state.symbol);
      }
   }
}

//+------------------------------------------------------------------+
// Step 3: M5 retest of breakout level or internal FVG/OB
//+------------------------------------------------------------------+
void CheckM5Retest(SymbolState &state)
{
   double m5High[], m5Low[], m5Open[], m5Close[];
   if(CopyHigh(state.symbol, PERIOD_M5, 1, 3, m5High) < 3) return;
   if(CopyLow(state.symbol, PERIOD_M5, 1, 3, m5Low) < 3) return;
   if(CopyOpen(state.symbol, PERIOD_M5, 1, 3, m5Open) < 3) return;
   if(CopyClose(state.symbol, PERIOD_M5, 1, 3, m5Close) < 3) return;

   double point = SymbolInfoDouble(state.symbol, SYMBOL_POINT);
   double retestTolerance = 5.0 * point;

   bool retestHeld = false;

   if(state.breakoutIsBuy)
   {
      // Pullback touched breakout level from above and held
      bool touched = (m5Low[2] <= state.breakoutLevel + retestTolerance);
      bool held    = (m5Close[2] > state.breakoutLevel && m5Close[2] > m5Open[2]);

      // Also check for M5 bullish FVG retest
      if(!touched)
         touched = CheckM5FVGRetest(state, true);

      retestHeld = touched && held;
   }
   else
   {
      // Pullback touched breakout level from below and held
      bool touched = (m5High[2] >= state.breakoutLevel - retestTolerance);
      bool held    = (m5Close[2] < state.breakoutLevel && m5Close[2] < m5Open[2]);

      if(!touched)
         touched = CheckM5FVGRetest(state, false);

      retestHeld = touched && held;
   }

   if(retestHeld)
   {
      ExecuteEntry(state);
   }
}

//+------------------------------------------------------------------+
// Check if price retested an M5 FVG (internal structure)
//+------------------------------------------------------------------+
bool CheckM5FVGRetest(SymbolState &state, bool lookingForBullish)
{
   double m5High[], m5Low[];
   if(CopyHigh(state.symbol, PERIOD_M5, 1, 6, m5High) < 6) return false;
   if(CopyLow(state.symbol, PERIOD_M5, 1, 6, m5Low) < 6) return false;

   double bid = SymbolInfoDouble(state.symbol, SYMBOL_BID);

   for(int i = 2; i < 6; i++)
   {
      if(lookingForBullish && m5Low[i] > m5High[i-2])
      {
         double fvgTop = m5Low[i];
         double fvgBot = m5High[i-2];
         if(bid >= fvgBot && bid <= fvgTop)
            return true;
      }
      if(!lookingForBullish && m5High[i] < m5Low[i-2])
      {
         double fvgTop = m5Low[i-2];
         double fvgBot = m5High[i];
         if(bid >= fvgBot && bid <= fvgTop)
            return true;
      }
   }
   return false;
}

//+------------------------------------------------------------------+
//| EXECUTE MARKET ORDER                                              |
//+------------------------------------------------------------------+
void ExecuteEntry(SymbolState &state)
{
   if(state.tradePlacedToday) return;
   if(!TimeWindowCheck(TimeCurrent())) return;

   double point = SymbolInfoDouble(state.symbol, SYMBOL_POINT);
   int digits   = (int)SymbolInfoInteger(state.symbol, SYMBOL_DIGITS);
   double bid   = SymbolInfoDouble(state.symbol, SYMBOL_BID);
   double ask   = SymbolInfoDouble(state.symbol, SYMBOL_ASK);

   double sl, tp, price;
   ENUM_ORDER_TYPE orderType;

   if(state.breakoutIsBuy)
   {
      orderType = ORDER_TYPE_BUY;
      price     = ask;
      sl        = NormalizeDouble(price - InpStopLossPips * point * 10, digits);
      tp        = NormalizeDouble(price + InpTakeProfitPips * point * 10, digits);
   }
   else
   {
      orderType = ORDER_TYPE_SELL;
      price     = bid;
      sl        = NormalizeDouble(price + InpStopLossPips * point * 10, digits);
      tp        = NormalizeDouble(price - InpTakeProfitPips * point * 10, digits);
   }

   string comment = StringFormat("Hermes_%s_%s",
                                 state.symbol,
                                 state.breakoutIsBuy ? "BUY" : "SELL");

   if(Trade.PositionOpen(state.symbol, orderType, InpBaseLotSize, price, sl, tp, comment))
   {
      state.tradePlacedToday = true;
      state.entryState       = STATE_DONE;
      PrintFormat("[%s] ENTRY %s @ %.5f | SL: %.5f | TP: %.5f | Lots: %.2f",
                  state.symbol,
                  state.breakoutIsBuy ? "BUY" : "SELL",
                  price, sl, tp, InpBaseLotSize);
   }
   else
   {
      PrintFormat("[%s] ORDER FAILED: %d - %s",
                  state.symbol, Trade.ResultRetcode(), Trade.ResultRetcodeDescription());
   }
}

//+------------------------------------------------------------------+
//| SCALE-IN LOGIC                                                    |
//+------------------------------------------------------------------+
void ScaleInCheck(SymbolState &state)
{
   if(state.scaledInToday) return;

   double totalProfit = GetSymbolFloatingProfit(state.symbol);

   if(totalProfit >= InpScaleProfitUSD)
   {
      double point = SymbolInfoDouble(state.symbol, SYMBOL_POINT);
      int digits   = (int)SymbolInfoInteger(state.symbol, SYMBOL_DIGITS);
      double bid   = SymbolInfoDouble(state.symbol, SYMBOL_BID);
      double ask   = SymbolInfoDouble(state.symbol, SYMBOL_ASK);

      double sl, tp, price;
      ENUM_ORDER_TYPE orderType;

      if(state.breakoutIsBuy)
      {
         orderType = ORDER_TYPE_BUY;
         price     = ask;
         sl        = NormalizeDouble(price - InpStopLossPips * point * 10, digits);
         tp        = NormalizeDouble(price + InpTakeProfitPips * point * 10, digits);
      }
      else
      {
         orderType = ORDER_TYPE_SELL;
         price     = bid;
         sl        = NormalizeDouble(price + InpStopLossPips * point * 10, digits);
         tp        = NormalizeDouble(price - InpTakeProfitPips * point * 10, digits);
      }

      string comment = StringFormat("Hermes_%s_SCALE", state.symbol);

      if(Trade.PositionOpen(state.symbol, orderType, InpScaleLotSize, price, sl, tp, comment))
      {
         state.scaledInToday = true;
         PrintFormat("[%s] SCALE-IN %s @ %.5f | Lots: %.2f | Trigger profit: $%.2f",
                     state.symbol,
                     state.breakoutIsBuy ? "BUY" : "SELL",
                     price, InpScaleLotSize, totalProfit);
      }
      else
      {
         PrintFormat("[%s] SCALE-IN FAILED: %d - %s",
                     state.symbol, Trade.ResultRetcode(), Trade.ResultRetcodeDescription());
      }
   }
}

//+------------------------------------------------------------------+
//| RISK MANAGEMENT: 35% DRAWDOWN FROM PEAK                         |
//+------------------------------------------------------------------+
void ManageRisk(SymbolState &state)
{
   double floatingProfit = GetSymbolFloatingProfit(state.symbol);

   if(floatingProfit > state.peakFloatingProfit)
      state.peakFloatingProfit = floatingProfit;

   if(state.peakFloatingProfit <= 0) return;

   double drawdownFromPeak = state.peakFloatingProfit - floatingProfit;
   double drawdownPct      = (drawdownFromPeak / state.peakFloatingProfit) * 100.0;

   if(drawdownPct >= InpDrawdownPct)
   {
      PrintFormat("[%s] DRAWDOWN PROTECTION: Peak $%.2f -> Current $%.2f (%.1f%% drawdown). Closing positions.",
                  state.symbol, state.peakFloatingProfit, floatingProfit, drawdownPct);

      CloseLosingPositions(state.symbol);

      state.peakFloatingProfit = GetSymbolFloatingProfit(state.symbol);
   }
}

//+------------------------------------------------------------------+
//| POSITION UTILITY FUNCTIONS                                       |
//+------------------------------------------------------------------+
double GetSymbolFloatingProfit(string symbol)
{
   double total = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PosInfo.SelectByIndex(i))
      {
         if(PosInfo.Symbol() == symbol && PosInfo.Magic() == InpMagicNumber)
            total += PosInfo.Profit() + PosInfo.Swap() + PosInfo.Commission();
      }
   }
   return total;
}

//+------------------------------------------------------------------+
void CloseLosingPositions(string symbol)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PosInfo.SelectByIndex(i))
      {
         if(PosInfo.Symbol() == symbol && PosInfo.Magic() == InpMagicNumber)
         {
            double pnl = PosInfo.Profit() + PosInfo.Swap() + PosInfo.Commission();
            if(pnl < 0)
            {
               if(!Trade.PositionClose(PosInfo.Ticket()))
               {
                  PrintFormat("[%s] Failed to close position #%d: %s",
                              symbol, PosInfo.Ticket(), Trade.ResultRetcodeDescription());
               }
            }
         }
      }
   }
}

//+------------------------------------------------------------------+
void CloseAllPositions(string symbol)
{
   int closed = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PosInfo.SelectByIndex(i))
      {
         if(PosInfo.Symbol() == symbol && PosInfo.Magic() == InpMagicNumber)
         {
            if(Trade.PositionClose(PosInfo.Ticket()))
               closed++;
            else
               PrintFormat("[%s] Failed to close position #%d: %s",
                           symbol, PosInfo.Ticket(), Trade.ResultRetcodeDescription());
         }
      }
   }
   if(closed > 0)
      PrintFormat("[%s] Session cutoff: closed %d position(s)", symbol, closed);
}

//+------------------------------------------------------------------+
//| H4 NEW BAR DETECTION                                             |
//+------------------------------------------------------------------+
bool IsNewH4Bar(string symbol)
{
   static datetime lastH4Bar[];
   static string   lastH4Sym[];
   static int      lastH4Count = 0;

   datetime h4Time[];
   if(CopyTime(symbol, PERIOD_H4, 0, 1, h4Time) < 1) return false;

   for(int i = 0; i < lastH4Count; i++)
   {
      if(lastH4Sym[i] == symbol)
      {
         if(lastH4Bar[i] != h4Time[0])
         {
            lastH4Bar[i] = h4Time[0];
            return true;
         }
         return false;
      }
   }

   lastH4Count++;
   ArrayResize(lastH4Bar, lastH4Count);
   ArrayResize(lastH4Sym, lastH4Count);
   lastH4Bar[lastH4Count - 1] = h4Time[0];
   lastH4Sym[lastH4Count - 1] = symbol;
   return true;
}

//+------------------------------------------------------------------+
//| H1 NEW BAR DETECTION                                             |
//+------------------------------------------------------------------+
bool IsNewH1Bar(string symbol)
{
   static datetime lastH1Bar[];
   static string   lastH1Sym[];
   static int      lastH1Count = 0;

   datetime h1Time[];
   if(CopyTime(symbol, PERIOD_H1, 0, 1, h1Time) < 1) return false;

   for(int i = 0; i < lastH1Count; i++)
   {
      if(lastH1Sym[i] == symbol)
      {
         if(lastH1Bar[i] != h1Time[0])
         {
            lastH1Bar[i] = h1Time[0];
            return true;
         }
         return false;
      }
   }

   lastH1Count++;
   ArrayResize(lastH1Bar, lastH1Count);
   ArrayResize(lastH1Sym, lastH1Count);
   lastH1Bar[lastH1Count - 1] = h1Time[0];
   lastH1Sym[lastH1Count - 1] = symbol;
   return true;
}

//+------------------------------------------------------------------+
//| CHART EVENT HANDLER (for visual debugging)                       |
//+------------------------------------------------------------------+
void OnChartEvent(const int id,
                  const long &lparam,
                  const double &dparam,
                  const string &sparam)
{
   // Reserved for future chart button / dashboard controls
}
//+------------------------------------------------------------------+
