#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <builtinvotes>
#include <custom_fakelag>

#define PLUGIN_VERSION   "1.7.0"
#define TEAM_SURVIVOR    2
#define TEAM_INFECTED    3
#define MUESTRAS_MIN     9    // revisiones (x2 s) antes de fijar el lag de alguien

ConVar g_cvEnabled;
ConVar g_cvAjusteMs;
ConVar g_cvAjusteSeg;
ConVar g_cvInterval;
ConVar g_cvMaxLag;
ConVar g_cvStep;
ConVar g_cvSmooth;
ConVar g_cvMargin;
ConVar g_cvDeadband;
ConVar g_cvFactor;
ConVar g_cvMinPlayers;
ConVar g_cvVoteTime;
ConVar g_cvVotePercent;

Handle g_hTimer;
Handle g_hVote;
bool   g_bVoteActive;
bool   g_bVoteTarget;   // true = la votacion en curso es para ACTIVAR

// Datos de la ultima medicion (los llena Compute)
float g_fBase[MAXPLAYERS + 1];     // ping base suavizado (EMA), sin contar el lag que pone el plugin
float g_fTarget[MAXPLAYERS + 1];   // lag objetivo de cada jugador
int   g_iPartner[MAXPLAYERS + 1];  // pareja en el otro equipo (0 = sin pareja)
bool  g_bValid[MAXPLAYERS + 1];
int   g_iMuestras[MAXPLAYERS + 1]; // mediciones de ping que lleva cada uno
float g_fHist[MAXPLAYERS + 1][MUESTRAS_MIN];   // las ultimas mediciones (para sacar la del medio)

// Reparto FIJO, guardado por SteamID: sobrevive cambios de lado, de mapa y reconexiones
enum struct Fijo
{
    char  socio[64];   // SteamID de su pareja en el otro equipo
    float lag;         // lag que se le pone (0 = es el de mayor ping de la pareja)
    int   veces;       // revisiones seguidas pidiendo un ajuste (+ o -, segun hacia donde)
}
StringMap g_mFijo;
int   g_iEquipoAntes[MAXPLAYERS + 1];
int   g_iEstable;                  // revisiones seguidas sin que nadie entre, salga o cambie de equipo
int   g_iCuantos[2];

public Plugin myinfo =
{
    name        = "CC Lag Fix (igualar equipos)",
    author      = "Kydium",
    description = "Empareja jugadores de ambos equipos por orden de ping y sube el lag real del de menor ping de cada pareja hasta igualar al otro. Se activa por votacion o por comando de admin.",
    version     = PLUGIN_VERSION,
    url         = ""
};

public void OnPluginStart()
{
    g_cvEnabled     = CreateConVar("cc_lagfix_enabled",      "1",    "1 = activo, 0 = desactivado (al desactivar se quita todo el lag).", 0, true, 0.0, true, 1.0);
    g_cvInterval    = CreateConVar("cc_lagfix_interval",     "2.0",  "Cada cuantos segundos se recalcula.", FCVAR_NOTIFY, true, 0.5, true, 10.0);
    g_cvMaxLag      = CreateConVar("cc_lagfix_maxlag",       "150.0", "Lag maximo (ms) que se le puede sumar a un jugador.", FCVAR_NOTIFY, true, 0.0, true, 300.0);
    g_cvStep        = CreateConVar("cc_lagfix_step",         "10.0", "Maximo cambio de lag (ms) por recalculo, para que no haya saltos bruscos.", FCVAR_NOTIFY, true, 1.0, true, 50.0);
    g_cvSmooth      = CreateConVar("cc_lagfix_smooth",       "0.3",  "Ya no se usa (ahora se toma la mediana de las mediciones).", FCVAR_NOTIFY, true, 0.05, true, 1.0);
    g_cvMargin      = CreateConVar("cc_lagfix_margin",       "12.0", "Ya no se usa (el reparto ahora es fijo).", FCVAR_NOTIFY, true, 0.0, true, 60.0);
    g_cvDeadband    = CreateConVar("cc_lagfix_deadband",     "4.0",  "Diferencia (ms) por debajo de la cual no se toca el lag actual.", FCVAR_NOTIFY, true, 0.0, true, 30.0);
    g_cvFactor      = CreateConVar("cc_lagfix_factor",       "1.0",  "Cuantos ms sube el ping medido por cada ms de lag puesto. Calibrar con sm_lagfix_status.", FCVAR_NOTIFY, true, 0.1, true, 4.0);
    g_cvMinPlayers  = CreateConVar("cc_lagfix_minplayers",   "1",    "Jugadores minimos por equipo para activar la igualacion.", FCVAR_NOTIFY, true, 1.0, true, 8.0);
    g_cvVoteTime    = CreateConVar("cc_lagfix_vote_time",    "20",   "Segundos que dura la votacion.", FCVAR_NOTIFY, true, 10.0, true, 60.0);
    g_cvVotePercent = CreateConVar("cc_lagfix_vote_percent", "50",   "Los SI deben ser MAS que este % de los jugadores en equipo (y mas que los NO). 0 = solo que SI > NO.", FCVAR_NOTIFY, true, 0.0, true, 100.0);

    g_mFijo = new StringMap();

    g_cvAjusteMs    = CreateConVar("cc_lagfix_ajuste_ms",    "15",   "Cambio de ping (ms) a partir del cual se corrige el lag de una pareja.", FCVAR_NOTIFY, true, 5.0, true, 100.0);
    g_cvAjusteSeg   = CreateConVar("cc_lagfix_ajuste_seg",   "30",   "Segundos seguidos que debe mantenerse ese cambio (un tiron corto no cuenta).", FCVAR_NOTIFY, true, 10.0, true, 300.0);

    AutoExecConfig(true, "cc_lagfix");

    g_cvEnabled.AddChangeHook(OnEnabledChanged);
    g_cvInterval.AddChangeHook(OnIntervalChanged);

    RegConsoleCmd("sm_lagfix",  Cmd_Vote, "Abre una votacion para activar o quitar la igualacion de ping entre equipos.");
    RegConsoleCmd("sm_igualar", Cmd_Vote, "Igual que sm_lagfix.");
    RegAdminCmd("sm_menulag", Cmd_MenuLag, ADMFLAG_GENERIC, "Menu del LagFix (admin).");
    RegAdminCmd("sm_lagfix_force",  Cmd_Force,  ADMFLAG_CONFIG, "Activa o quita la igualacion SIN votacion. Uso: sm_lagfix_force [1|0|on|off] (sin argumento = alternar)");
    RegAdminCmd("sm_lagfix_recalcular", Cmd_Recalcular, ADMFLAG_CONFIG, "Borra el reparto de lag y lo calcula de nuevo.");
    RegAdminCmd("sm_lagfix_status", Cmd_Status, ADMFLAG_CONFIG, "Muestra por jugador: ping medido, lag puesto, ping base, objetivo y pareja.");

    StartTimer();
}

public void OnPluginEnd()
{
    ResetAll();
}

void StartTimer()
{
    delete g_hTimer;
    g_hTimer = CreateTimer(g_cvInterval.FloatValue, Timer_Tick, _, TIMER_REPEAT);
}

public void OnIntervalChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
    StartTimer();
}

public void OnEnabledChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
    if (!convar.BoolValue)
    {
        ResetAll();
        g_mFijo.Clear();
    }
    g_iEstable = 0;
    // sin aviso en el chat: la igualacion trabaja en silencio
}

void ResetAll()
{
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;

        if (CFakeLag_GetPlayerLatency(i) > 0.0)
            CFakeLag_SetPlayerLatency(i, 0.0);
    }
}

// ---------------------------------------------------------------------
//  Votacion (panel de voto nativo del juego, via BuiltinVotes)
// ---------------------------------------------------------------------

public Action Cmd_Vote(int client, int args)
{
    if (client == 0)
    {
        ReplyToCommand(client, "[LagFix] Las votaciones son para jugadores. Desde la consola usa sm_lagfix_force.");
        return Plugin_Handled;
    }

    int team = GetClientTeam(client);
    if (team != TEAM_SURVIVOR && team != TEAM_INFECTED)
    {
        ReplyToCommand(client, "[LagFix] Solo los jugadores que estan en un equipo pueden iniciar la votacion.");
        return Plugin_Handled;
    }

    if (IsBuiltinVoteInProgress())
    {
        ReplyToCommand(client, "[LagFix] Ya hay una votacion en curso.");
        return Plugin_Handled;
    }

    int delay = CheckBuiltinVoteDelay();
    if (delay > 0)
    {
        ReplyToCommand(client, "[LagFix] Espera %d segundos para iniciar otra votacion.", delay);
        return Plugin_Handled;
    }

    StartVote(client);
    return Plugin_Handled;
}

void StartVote(int client)
{
    int voters[MAXPLAYERS + 1];
    int total = 0;

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;

        int t = GetClientTeam(i);
        if (t != TEAM_SURVIVOR && t != TEAM_INFECTED)
            continue;

        voters[total++] = i;
    }

    g_bVoteTarget = !g_cvEnabled.BoolValue;

    char title[64];
    if (g_bVoteTarget)
        strcopy(title, sizeof(title), "Igualar el ping entre equipos?");
    else
        strcopy(title, sizeof(title), "Quitar la igualacion de ping?");

    g_hVote = CreateBuiltinVote(VoteActionHandler, BuiltinVoteType_Custom_YesNo, BuiltinVoteAction_Cancel | BuiltinVoteAction_VoteEnd | BuiltinVoteAction_End);
    if (g_hVote == null)
    {
        ReplyToCommand(client, "[LagFix] No se pudo crear la votacion.");
        return;
    }

    SetBuiltinVoteArgument(g_hVote, title);
    SetBuiltinVoteInitiator(g_hVote, client);
    SetBuiltinVoteResultCallback(g_hVote, VoteResultHandler);

    if (!DisplayBuiltinVote(g_hVote, voters, total, g_cvVoteTime.IntValue))
    {
        g_hVote = null;
        ReplyToCommand(client, "[LagFix] No se pudo mostrar la votacion.");
        return;
    }

    g_bVoteActive = true;
    FakeClientCommand(client, "Vote Yes");

    LogAction(client, -1, "\"%L\" inicio una votacion de LagFix (%s).", client, g_bVoteTarget ? "activar" : "desactivar");
}

void VoteActionHandler(Handle vote, BuiltinVoteAction action, int param1, int param2)
{
    switch (action)
    {
        case BuiltinVoteAction_End:
        {
            delete vote;
            g_hVote       = null;
            g_bVoteActive = false;
        }
        case BuiltinVoteAction_Cancel:
        {
            DisplayBuiltinVoteFail(vote, view_as<BuiltinVoteFailReason>(param1));
        }
    }
}

void VoteResultHandler(Handle vote, int num_votes, int num_clients, const int[][] client_info, int num_items, const int[][] item_info)
{
    int yes = 0;

    for (int i = 0; i < num_items; i++)
    {
        if (item_info[i][BUILTINVOTEINFO_ITEM_INDEX] == BUILTINVOTES_VOTE_YES)
            yes = item_info[i][BUILTINVOTEINFO_ITEM_VOTES];
    }

    int no  = num_votes - yes;
    int pct = g_cvVotePercent.IntValue;

    char text[48];

    if (yes > no && yes * 100 > pct * num_clients)
    {
        if (g_bVoteTarget)
            strcopy(text, sizeof(text), "Igualacion de ping ACTIVADA");
        else
            strcopy(text, sizeof(text), "Igualacion de ping DESACTIVADA");

        DisplayBuiltinVotePass(vote, text);
        LogAction(-1, -1, "Votacion de LagFix aprobada (SI %d, NO %d, jugadores %d).", yes, no, num_clients);

        g_cvEnabled.SetBool(g_bVoteTarget);
        return;
    }

    DisplayBuiltinVoteFail(vote, BuiltinVoteFail_Loses);
    LogAction(-1, -1, "Votacion de LagFix rechazada (SI %d, NO %d, jugadores %d).", yes, no, num_clients);
}

// ---------------------------------------------------------------------
//  Comando de admin: sin votacion
// ---------------------------------------------------------------------

public Action Cmd_Force(int client, int args)
{
    bool newState;

    if (args < 1)
    {
        newState = !g_cvEnabled.BoolValue;
    }
    else
    {
        char arg[16];
        GetCmdArg(1, arg, sizeof(arg));

        if (StrEqual(arg, "1") || StrEqual(arg, "on", false))
        {
            newState = true;
        }
        else if (StrEqual(arg, "0") || StrEqual(arg, "off", false))
        {
            newState = false;
        }
        else
        {
            ReplyToCommand(client, "[LagFix] Uso: sm_lagfix_force [1|0|on|off]  (sin argumento = alternar)");
            return Plugin_Handled;
        }
    }

    // Si hay una votacion de LagFix en curso, se cancela para que no pise la decision del admin.
    if (g_bVoteActive && IsBuiltinVoteInProgress())
        CancelBuiltinVote();

    LogAction(client, -1, "\"%L\" forzo la igualacion de ping: %s.", client, newState ? "ACTIVADA" : "DESACTIVADA");
    g_cvEnabled.SetBool(newState);
    ReplyToCommand(client, "[LagFix] Igualacion %s (sin votacion).", newState ? "ACTIVADA" : "DESACTIVADA");

    return Plugin_Handled;
}

// ---------------------------------------------------------------------
//  Logica de igualacion: jugador contra jugador por orden de ping
// ---------------------------------------------------------------------
//  Se emparejan por orden de ping (el mayor de un equipo con el mayor del otro) y en
//  cada pareja se sube el lag del que tiene MENOS. Ese reparto se calcula UNA vez y queda
//  fijo por SteamID. Las parejas solo cambian si alguien sale o entra, o en una campaña
//  nueva. La cantidad de lag se corrige si el ping cambia y se mantiene (AjustarParejas).
// ---------------------------------------------------------------------

public void OnMapStart()
{
    // campaña nueva (primer mapa): se vuelve a medir y repartir
    char sMapa[64];
    GetCurrentMap(sMapa, sizeof(sMapa));
    if (StrContains(sMapa, "m1_") != -1)
        g_mFijo.Clear();
    g_iEstable = 0;
}

public void OnClientDisconnect(int client)
{
    g_iMuestras[client] = 0;
    g_bValid[client]  = false;
    g_fTarget[client] = 0.0;
    g_iPartner[client] = 0;
}

public Action Timer_Tick(Handle timer)
{
    // Se mide siempre (aunque este desactivado) para que sm_lagfix_status
    // tenga datos y el suavizado ya este calentado al activar.
    Compute();

    if (g_cvEnabled.BoolValue)
        Apply();

    return Plugin_Continue;
}

void Compute()
{
    int   teamOf[MAXPLAYERS + 1];
    bool  bCambio = false;
    bool  bCargando = false;
    g_iCuantos[0] = 0;
    g_iCuantos[1] = 0;

    for (int i = 1; i <= MaxClients; i++)
    {
        g_bValid[i]   = false;
        g_fTarget[i]  = 0.0;
        g_iPartner[i] = 0;
        teamOf[i]     = 0;

        if (IsClientConnected(i) && !IsFakeClient(i) && (!IsClientInGame(i) || GetClientTeam(i) == 0))
            bCargando = true;

        int team = 0;
        if (IsClientInGame(i) && !IsFakeClient(i))
            team = GetClientTeam(i);
        if (team != TEAM_SURVIVOR && team != TEAM_INFECTED)
            team = 0;
        if (team != g_iEquipoAntes[i])
        {
            g_iEquipoAntes[i] = team;
            bCambio = true;
        }
        if (team == 0)
            continue;

        g_iCuantos[team - TEAM_SURVIVOR]++;
        teamOf[i] = team;
        g_bValid[i] = true;

        float lat = GetClientAvgLatency(i, NetFlow_Both);
        if (lat < 0.0)
            continue;

        // ping base = lo medido - lo que sube por el lag que ya le pusimos
        float est = lat * 1000.0 - g_cvFactor.FloatValue * CFakeLag_GetPlayerLatency(i);
        if (est < 0.0)
            est = 0.0;

        // se usa la medicion del medio (mediana): un tiron de 900 ms no cambia el resultado
        g_fHist[i][g_iMuestras[i] % MUESTRAS_MIN] = est;
        g_iMuestras[i]++;
        g_fBase[i] = Mediana(i);
    }

    g_iEstable = bCambio ? 0 : g_iEstable + 1;

    // Parejas nuevas solo cuando los equipos llevan quietos unos segundos (y ya cargaron todos,
    // salvo que alguien lleve mas de un minuto pegado)
    int minPlayers = g_cvMinPlayers.IntValue;
    if (g_cvEnabled.BoolValue && g_iEstable >= MUESTRAS_MIN && (!bCargando || g_iEstable >= 30)
        && g_iCuantos[0] >= minPlayers && g_iCuantos[1] >= minPlayers)
    {
        EmparejarLibres(teamOf);
    }

    if (g_cvEnabled.BoolValue)
        AjustarParejas(teamOf);

    // Aplicar lo guardado (no se recalcula: por eso no cambia durante la partida)
    for (int i = 1; i <= MaxClients; i++)
    {
        Fijo f;
        if (!teamOf[i] || !LeerFijo(i, f))
            continue;
        g_fTarget[i]  = f.lag;
        g_iPartner[i] = SocioDe(i, teamOf);
    }
}

float Mediana(int client)
{
    int n = g_iMuestras[client] < MUESTRAS_MIN ? g_iMuestras[client] : MUESTRAS_MIN;
    float v[MUESTRAS_MIN];
    for (int k = 0; k < n; k++)
    {
        float x = g_fHist[client][k];
        int pos = k;
        while (pos > 0 && v[pos - 1] > x)
        {
            v[pos] = v[pos - 1];
            pos--;
        }
        v[pos] = x;
    }
    return v[n / 2];
}

bool LeerFijo(int client, Fijo f)
{
    char id[64];
    if (!GetClientAuthId(client, AuthId_Steam2, id, sizeof(id)))
        return false;
    return g_mFijo.GetArray(id, f, sizeof(f));
}

// Su pareja, si esta en el equipo contrario y tambien lo tiene a el como pareja (si no, 0)
int SocioDe(int client, const int[] teamOf)
{
    Fijo f, otro;
    char miId[64], id[64];
    if (!LeerFijo(client, f) || !GetClientAuthId(client, AuthId_Steam2, miId, sizeof(miId)))
        return 0;

    for (int p = 1; p <= MaxClients; p++)
    {
        if (!teamOf[p] || teamOf[p] == teamOf[client])
            continue;
        if (GetClientAuthId(p, AuthId_Steam2, id, sizeof(id)) && StrEqual(id, f.socio)
            && LeerFijo(p, otro) && StrEqual(otro.socio, miId))
            return p;
    }
    return 0;
}

// Solo toca a los que no tienen pareja (nuevos, o su pareja se fue). Los demas no se mueven.
void EmparejarLibres(const int[] teamOf)
{
    int libres[2][MAXPLAYERS + 1];
    int n[2];

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!teamOf[i] || g_iMuestras[i] < MUESTRAS_MIN || SocioDe(i, teamOf) != 0)
            continue;

        // insertar ordenado de mayor a menor ping base
        int t = teamOf[i] - TEAM_SURVIVOR;
        int pos = n[t];
        while (pos > 0 && g_fBase[libres[t][pos - 1]] < g_fBase[i])
        {
            libres[t][pos] = libres[t][pos - 1];
            pos--;
        }
        libres[t][pos] = i;
        n[t]++;
    }

    float factor = g_cvFactor.FloatValue;
    float maxLag = g_cvMaxLag.FloatValue;
    int pares = n[0] < n[1] ? n[0] : n[1];

    for (int r = 0; r < pares; r++)
    {
        int a = libres[0][r];
        int b = libres[1][r];

        char idA[64], idB[64];
        if (!GetClientAuthId(a, AuthId_Steam2, idA, sizeof(idA))
            || !GetClientAuthId(b, AuthId_Steam2, idB, sizeof(idB)))
            continue;

        float diff = (g_fBase[a] - g_fBase[b]) / factor;   // > 0: a tiene mas ping, se sube b
        Fijo fa, fb;
        strcopy(fa.socio, sizeof(fa.socio), idB);
        strcopy(fb.socio, sizeof(fb.socio), idA);
        fa.veces = 0;
        fb.veces = 0;
        fa.lag = (diff < 0.0) ? -diff : 0.0;
        fb.lag = (diff > 0.0) ?  diff : 0.0;
        if (fa.lag > maxLag) fa.lag = maxLag;
        if (fb.lag > maxLag) fb.lag = maxLag;

        g_mFijo.SetArray(idA, fa, sizeof(fa));
        g_mFijo.SetArray(idB, fb, sizeof(fb));
        LogMessage("[LagFix] Reparto fijo: %N (+%.0f ms) con %N (+%.0f ms)", a, fa.lag, b, fb.lag);
    }
}

// Las parejas no cambian, pero si el ping de una mejora o empeora y SE MANTIENE, se corrige su lag
void AjustarParejas(const int[] teamOf)
{
    float umbral = g_cvAjusteMs.FloatValue;
    float maxLag = g_cvMaxLag.FloatValue;
    int necesarias = RoundToCeil(g_cvAjusteSeg.FloatValue / g_cvInterval.FloatValue);

    for (int a = 1; a <= MaxClients; a++)
    {
        if (!teamOf[a])
            continue;
        int b = SocioDe(a, teamOf);
        if (b <= a)                      // sin pareja, o ya se reviso desde el otro
            continue;

        Fijo fa, fb;
        char idA[64], idB[64];
        if (!LeerFijo(a, fa) || !LeerFijo(b, fb)
            || !GetClientAuthId(a, AuthId_Steam2, idA, sizeof(idA))
            || !GetClientAuthId(b, AuthId_Steam2, idB, sizeof(idB)))
            continue;

        // Solo se evalua con los dos ya medidos y con su lag puesto del todo
        bool bListos = g_iMuestras[a] >= MUESTRAS_MIN && g_iMuestras[b] >= MUESTRAS_MIN
            && FloatAbs(CFakeLag_GetPlayerLatency(a) - fa.lag) <= g_cvDeadband.FloatValue + 1.0
            && FloatAbs(CFakeLag_GetPlayerLatency(b) - fb.lag) <= g_cvDeadband.FloatValue + 1.0;

        float diff = (g_fBase[a] - g_fBase[b]) / g_cvFactor.FloatValue;   // > 0: hay que subir b
        if (diff >  maxLag) diff =  maxLag;
        if (diff < -maxLag) diff = -maxLag;
        float cambio = diff - (fb.lag - fa.lag);

        if (!bListos || FloatAbs(cambio) < umbral)
        {
            fa.veces = 0;
        }
        else if (cambio > 0.0)
        {
            fa.veces = (fa.veces > 0) ? fa.veces + 1 : 1;
        }
        else
        {
            fa.veces = (fa.veces < 0) ? fa.veces - 1 : -1;
        }

        if (fa.veces >= necesarias || fa.veces <= -necesarias)
        {
            fa.lag = (diff < 0.0) ? -diff : 0.0;
            fb.lag = (diff > 0.0) ?  diff : 0.0;
            fa.veces = 0;
            g_mFijo.SetArray(idB, fb, sizeof(fb));
            LogMessage("[LagFix] Ajuste: %N (+%.0f ms) con %N (+%.0f ms)", a, fa.lag, b, fb.lag);
        }
        g_mFijo.SetArray(idA, fa, sizeof(fa));
    }
}

public Action Cmd_Recalcular(int client, int args)
{
    g_mFijo.Clear();
    g_iEstable = MUESTRAS_MIN;   // los que ya estan medidos se reparten en el siguiente recalculo
    LogAction(client, -1, "\"%L\" pidio recalcular el reparto de lag.", client);
    ReplyToCommand(client, "[LagFix] Reparto borrado: se calcula de nuevo en unos segundos.");
    return Plugin_Handled;
}

void Apply()
{
    float step     = g_cvStep.FloatValue;
    float deadband = g_cvDeadband.FloatValue;

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;

        float cur = CFakeLag_GetPlayerLatency(i);

        if (!g_bValid[i])
        {
            // Espectador o sin equipo: sin lag. Si solo falta el dato de latencia, no se toca.
            if (GetClientTeam(i) < TEAM_SURVIVOR && cur > 0.0)
                CFakeLag_SetPlayerLatency(i, 0.0);
            continue;
        }

        float desired = g_fTarget[i];
        float delta   = desired - cur;

        if (FloatAbs(delta) < deadband)
        {
            if (desired <= 0.0 && cur > 0.0)
                CFakeLag_SetPlayerLatency(i, 0.0);
            continue;
        }

        if (delta > step)
            delta = step;
        else if (delta < -step)
            delta = -step;

        float newLag = cur + delta;
        if (newLag < 0.0)
            newLag = 0.0;

        CFakeLag_SetPlayerLatency(i, newLag);
    }
}

public Action Cmd_Status(int client, int args)
{
    ReplyToCommand(client, "[LagFix] activo=%d factor=%.2f maxlag=%.0f step=%.0f deadband=%.0f smooth=%.2f margin=%.0f",
        g_cvEnabled.IntValue, g_cvFactor.FloatValue, g_cvMaxLag.FloatValue, g_cvStep.FloatValue,
        g_cvDeadband.FloatValue, g_cvSmooth.FloatValue, g_cvMargin.FloatValue);
    ReplyToCommand(client, "[LagFix] votacion: duracion=%ds, SI > NO y SI > %d%% de los jugadores en equipo",
        g_cvVoteTime.IntValue, g_cvVotePercent.IntValue);

    if (g_iCuantos[0] < g_cvMinPlayers.IntValue || g_iCuantos[1] < g_cvMinPlayers.IntValue)
    {
        ReplyToCommand(client, "[LagFix] Faltan jugadores: survivors=%d infected=%d (minimo %d por equipo).",
            g_iCuantos[0], g_iCuantos[1], g_cvMinPlayers.IntValue);
    }

    for (int t = 0; t < 2; t++)
    {
        ReplyToCommand(client, "[LagFix] %s:", t == 0 ? "Survivors" : "Infected");

        for (int c = 1; c <= MaxClients; c++)
        {
            if (!IsClientInGame(c) || IsFakeClient(c) || GetClientTeam(c) != t + TEAM_SURVIVOR)
                continue;

            float lat = GetClientAvgLatency(c, NetFlow_Both);
            char partner[MAX_NAME_LENGTH + 8];

            if (g_iPartner[c] > 0 && IsClientInGame(g_iPartner[c]))
                Format(partner, sizeof(partner), "%N", g_iPartner[c]);
            else
                strcopy(partner, sizeof(partner), "(sin pareja)");

            ReplyToCommand(client, "  %N medido=%.0fms lag=%.0fms base=%.0fms fijado=%.0fms pareja=%s",
                c, lat * 1000.0, CFakeLag_GetPlayerLatency(c), g_fBase[c], g_fTarget[c], partner);
        }
    }

    return Plugin_Handled;
}

// ---------------------------------------------------------------------
//  Menu: !menulag
// ---------------------------------------------------------------------

public Action Cmd_MenuLag(int client, int args)
{
    if (client == 0 || !IsClientInGame(client)) return Plugin_Handled;

    bool bActivo = g_cvEnabled.BoolValue;
    Menu menu = new Menu(MenuHandler_Lag);
    menu.SetTitle("Ping :: igualacion %s", bActivo ? "ACTIVADA" : "DESACTIVADA");
    menu.AddItem("sm_lagfix", bActivo ? "Votar: quitar la igualacion" : "Votar: activar la igualacion");
    if (CheckCommandAccess(client, "sm_lagfix_force", ADMFLAG_CONFIG))
    {
        menu.AddItem("sm_lagfix_force", bActivo ? "[Admin] Quitar sin votacion" : "[Admin] Activar sin votacion");
        menu.AddItem("sm_lagfix_recalcular", "[Admin] Recalcular el reparto");
        menu.AddItem("sm_lagfix_status", "[Admin] Ver estado (en la consola)");
    }
    menu.Display(client, 20);
    return Plugin_Handled;
}

public int MenuHandler_Lag(Menu menu, MenuAction action, int param1, int param2)
{
    if (action == MenuAction_Select)
    {
        char sCmd[32];
        menu.GetItem(param2, sCmd, sizeof(sCmd));
        if (StrEqual(sCmd, "sm_lagfix_status"))
        {
            // la lista es larga: va a la consola para no llenar el chat
            FakeClientCommand(param1, "%s", sCmd);
            PrintToChat(param1, "[LagFix] Abre la consola para ver el estado.");
        }
        else MenuEjecutar(param1, sCmd);
    }
    else if (action == MenuAction_End) delete menu;
    return 0;
}

// Ejecuta el comando como si el jugador lo hubiera escrito (las respuestas le salen en el chat)
void MenuEjecutar(int client, const char[] sCmd)
{
    ReplySource antes = SetCmdReplySource(SM_REPLY_TO_CHAT);
    FakeClientCommand(client, "%s", sCmd);
    SetCmdReplySource(antes);
}
