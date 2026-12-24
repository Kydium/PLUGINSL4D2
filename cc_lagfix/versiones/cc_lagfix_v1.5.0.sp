#pragma semicolon 1
#pragma newdecls required

#define AUTOLOAD_EXTENSIONS
#define REQUIRE_EXTENSIONS
#include <sourcemod>
#include <builtinvotes>
#include <custom_fakelag>

#define PLUGIN_VERSION   "1.5.0"
#define TEAM_SURVIVOR    2
#define TEAM_INFECTED    3

ConVar g_cvEnabled;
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
bool  g_bHasEma[MAXPLAYERS + 1];
int   g_iOrder[2][MAXPLAYERS + 1]; // por equipo, clientes ordenados de mayor a menor ping base
int   g_iOrderN[2];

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
    g_cvSmooth      = CreateConVar("cc_lagfix_smooth",       "0.3",  "Suavizado del ping medido (0.05 = muy lento y estable, 1.0 = sin suavizar).", FCVAR_NOTIFY, true, 0.05, true, 1.0);
    g_cvMargin      = CreateConVar("cc_lagfix_margin",       "12.0", "Dos jugadores del mismo equipo solo cambian de puesto si su ping base difiere en mas de esto (ms). Evita que las parejas salten por ruido.", FCVAR_NOTIFY, true, 0.0, true, 60.0);
    g_cvDeadband    = CreateConVar("cc_lagfix_deadband",     "4.0",  "Diferencia (ms) por debajo de la cual no se toca el lag actual.", FCVAR_NOTIFY, true, 0.0, true, 30.0);
    g_cvFactor      = CreateConVar("cc_lagfix_factor",       "1.0",  "Cuantos ms sube el ping medido por cada ms de lag puesto. Calibrar con sm_lagfix_status.", FCVAR_NOTIFY, true, 0.1, true, 4.0);
    g_cvMinPlayers  = CreateConVar("cc_lagfix_minplayers",   "1",    "Jugadores minimos por equipo para activar la igualacion.", FCVAR_NOTIFY, true, 1.0, true, 8.0);
    g_cvVoteTime    = CreateConVar("cc_lagfix_vote_time",    "20",   "Segundos que dura la votacion.", FCVAR_NOTIFY, true, 10.0, true, 60.0);
    g_cvVotePercent = CreateConVar("cc_lagfix_vote_percent", "50",   "Los SI deben ser MAS que este % de los jugadores en equipo (y mas que los NO). 0 = solo que SI > NO.", FCVAR_NOTIFY, true, 0.0, true, 100.0);

    AutoExecConfig(true, "cc_lagfix");

    g_cvEnabled.AddChangeHook(OnEnabledChanged);
    g_cvInterval.AddChangeHook(OnIntervalChanged);

    RegConsoleCmd("sm_lagfix",  Cmd_Vote, "Abre una votacion para activar o quitar la igualacion de ping entre equipos.");
    RegConsoleCmd("sm_igualar", Cmd_Vote, "Igual que sm_lagfix.");
    RegAdminCmd("sm_menulag", Cmd_MenuLag, ADMFLAG_GENERIC, "Menu del LagFix (admin).");
    RegAdminCmd("sm_lagfix_force",  Cmd_Force,  ADMFLAG_CONFIG, "Activa o quita la igualacion SIN votacion. Uso: sm_lagfix_force [1|0|on|off] (sin argumento = alternar)");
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
        ResetAll();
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
//  Cada equipo se ordena de MAYOR a MENOR ping base. El puesto 1 de un
//  equipo se empareja con el puesto 1 del otro, el 2 con el 2, etc.
//  En cada pareja se sube el lag del que tiene MENOS ping hasta igualar
//  al que tiene mas. Si un equipo tiene mas jugadores, los que sobran
//  (los de menor ping) no tienen pareja y no reciben lag.
//
//  Para que las parejas no cambien por ruido en la medicion:
//   - el ping base se suaviza (media movil exponencial, cc_lagfix_smooth)
//   - el orden es "pegajoso": dos jugadores solo intercambian puesto si
//     la diferencia supera cc_lagfix_margin.
// ---------------------------------------------------------------------

public void OnClientDisconnect(int client)
{
    g_bHasEma[client] = false;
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

// Mantiene g_iOrder[t] = clientes del equipo t ordenados por g_fBase descendente,
// conservando el orden anterior (pegajoso).
void RebuildOrder(const int[] teamOf)
{
    for (int t = 0; t < 2; t++)
    {
        int kept = 0;

        // 1) conservar los que siguen en este equipo
        for (int j = 0; j < g_iOrderN[t]; j++)
        {
            int c = g_iOrder[t][j];
            if (teamOf[c] == t + TEAM_SURVIVOR)
                g_iOrder[t][kept++] = c;
        }

        // 2) insertar los nuevos en su lugar (orden descendente normal)
        for (int i = 1; i <= MaxClients; i++)
        {
            if (teamOf[i] != t + TEAM_SURVIVOR)
                continue;

            bool found = false;
            for (int j = 0; j < kept; j++)
            {
                if (g_iOrder[t][j] == i)
                {
                    found = true;
                    break;
                }
            }
            if (found)
                continue;

            int pos = kept;
            while (pos > 0 && g_fBase[g_iOrder[t][pos - 1]] < g_fBase[i])
            {
                g_iOrder[t][pos] = g_iOrder[t][pos - 1];
                pos--;
            }
            g_iOrder[t][pos] = i;
            kept++;
        }

        g_iOrderN[t] = kept;

        // 3) pasadas de burbuja con margen: solo se intercambia si la diferencia > margen
        float margin = g_cvMargin.FloatValue;
        for (int pass = 0; pass < kept; pass++)
        {
            bool changed = false;
            for (int j = 0; j < kept - 1; j++)
            {
                int a = g_iOrder[t][j];
                int b = g_iOrder[t][j + 1];
                if (g_fBase[b] > g_fBase[a] + margin)
                {
                    g_iOrder[t][j]     = b;
                    g_iOrder[t][j + 1] = a;
                    changed = true;
                }
            }
            if (!changed)
                break;
        }
    }
}

void Compute()
{
    int   teamOf[MAXPLAYERS + 1];
    float factor = g_cvFactor.FloatValue;
    float alpha  = g_cvSmooth.FloatValue;
    float maxLag = g_cvMaxLag.FloatValue;

    for (int i = 1; i <= MaxClients; i++)
    {
        g_bValid[i]   = false;
        g_fTarget[i]  = 0.0;
        g_iPartner[i] = 0;
        teamOf[i]     = 0;

        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;

        int team = GetClientTeam(i);
        if (team != TEAM_SURVIVOR && team != TEAM_INFECTED)
            continue;

        float lat = GetClientAvgLatency(i, NetFlow_Both);
        if (lat < 0.0)
            continue;

        // ping base = lo medido - lo que sube por el lag que ya le pusimos
        float est = lat * 1000.0 - factor * CFakeLag_GetPlayerLatency(i);
        if (est < 0.0)
            est = 0.0;

        if (!g_bHasEma[i])
        {
            g_fBase[i]   = est;
            g_bHasEma[i] = true;
        }
        else
        {
            g_fBase[i] += alpha * (est - g_fBase[i]);
        }

        g_bValid[i] = true;
        teamOf[i]   = team;
    }

    RebuildOrder(teamOf);

    int minPlayers = g_cvMinPlayers.IntValue;
    if (g_iOrderN[0] < minPlayers || g_iOrderN[1] < minPlayers)
        return;

    int pairs = g_iOrderN[0] < g_iOrderN[1] ? g_iOrderN[0] : g_iOrderN[1];

    for (int r = 0; r < pairs; r++)
    {
        int a = g_iOrder[0][r];
        int b = g_iOrder[1][r];

        g_iPartner[a] = b;
        g_iPartner[b] = a;

        float diff = g_fBase[a] - g_fBase[b];   // > 0: a tiene mas ping, se sube b

        if (diff > 0.0)
        {
            g_fTarget[b] = diff / factor;
            if (g_fTarget[b] > maxLag)
                g_fTarget[b] = maxLag;
        }
        else if (diff < 0.0)
        {
            g_fTarget[a] = -diff / factor;
            if (g_fTarget[a] > maxLag)
                g_fTarget[a] = maxLag;
        }
    }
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

    if (g_iOrderN[0] < g_cvMinPlayers.IntValue || g_iOrderN[1] < g_cvMinPlayers.IntValue)
    {
        ReplyToCommand(client, "[LagFix] Faltan jugadores: survivors=%d infected=%d (minimo %d por equipo).",
            g_iOrderN[0], g_iOrderN[1], g_cvMinPlayers.IntValue);
    }

    // Ultima medicion (la del ultimo tick), por puesto en cada equipo.
    for (int t = 0; t < 2; t++)
    {
        ReplyToCommand(client, "[LagFix] %s (de mayor a menor ping base):", t == 0 ? "Survivors" : "Infected");

        for (int j = 0; j < g_iOrderN[t]; j++)
        {
            int c = g_iOrder[t][j];
            if (!IsClientInGame(c))
                continue;

            float lat = GetClientAvgLatency(c, NetFlow_Both);
            char partner[MAX_NAME_LENGTH + 8];

            if (g_iPartner[c] > 0 && IsClientInGame(g_iPartner[c]))
                Format(partner, sizeof(partner), "%N", g_iPartner[c]);
            else
                strcopy(partner, sizeof(partner), "(sin pareja)");

            ReplyToCommand(client, "  #%d %N medido=%.0fms lag=%.0fms base=%.0fms objetivo=%.0fms pareja=%s",
                j + 1, c, lat * 1000.0, CFakeLag_GetPlayerLatency(c), g_fBase[c], g_fTarget[c], partner);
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
