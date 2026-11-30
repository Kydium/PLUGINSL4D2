/*
 * cc_tabpanel.sp - ClubCampestre
 * Exporta el "tab" de la partida (equipos, vida, kills, MMR y puntaje versus)
 * a un JSON que lee cc_tabpanel_push.py y lo manda a PhoneBox (celular).
 *
 * Salida: addons/sourcemod/data/cc_tabpanel.json (cvar sm_tabpanel_file)
 * MMR:    lee mmr_players (steamid Steam2, mmr) de la DB SQLite l4d2_mmr
 */

#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>

#define PLUGIN_VERSION "1.1.0"

#define TEAM_SURVIVOR 2
#define TEAM_INFECTED 3
#define ZC_TANK       8

public Plugin myinfo =
{
	name        = "CC TabPanel",
	author      = "Kydium",
	description = "Exporta el tab (equipos, vida, kills, MMR) a JSON para PhoneBox",
	version     = PLUGIN_VERSION,
	url         = "https://github.com/Kydium"
};

ConVar g_cvEnable;
ConVar g_cvInterval;
ConVar g_cvFile;
ConVar g_cvMMR;
ConVar g_cvKills;
ConVar g_cvBots;
ConVar g_cvTitulo;
ConVar g_cvGamemode;
ConVar g_cvPillsDecay;

Database g_DB = null;
Handle   g_hTimer = null;

int  g_iMMR[MAXPLAYERS + 1];
bool g_bMMR[MAXPLAYERS + 1];
int  g_iKillsSI[MAXPLAYERS + 1];
int  g_iKillsCI[MAXPLAYERS + 1];

char g_sPath[PLATFORM_MAX_PATH];
bool g_bErrorArchivo = false;

// Buffers globales para no cargar la pila del plugin
char g_sSurv[4096];
char g_sInf[4096];
char g_sTabS[4096];   // datos estructurados (numeros) para el widget HTML
char g_sTabI[4096];
char g_sOut[20480];

static const char g_sClases[][] =
{
	"", "Smoker", "Boomer", "Hunter", "Spitter", "Jockey", "Charger", "Witch", "Tank"
};

// ============================================================
// INICIO
// ============================================================
public void OnPluginStart()
{
	g_cvEnable   = CreateConVar("sm_tabpanel_enable",   "1",    "Activa la exportacion del tab a JSON", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_cvInterval = CreateConVar("sm_tabpanel_interval", "2.0",  "Segundos entre cada escritura del JSON", 0, true, 0.5, true, 30.0);
	g_cvFile     = CreateConVar("sm_tabpanel_file",     "data/cc_tabpanel.json", "Ruta del JSON, relativa a addons/sourcemod");
	g_cvMMR      = CreateConVar("sm_tabpanel_mmr",      "1",    "Muestra el MMR de cada jugador (tabla mmr_players de l4d2_mmr)", 0, true, 0.0, true, 1.0);
	g_cvKills    = CreateConVar("sm_tabpanel_kills",    "1",    "Muestra kills de especiales (SI) y comunes (CI) por ronda", 0, true, 0.0, true, 1.0);
	g_cvBots     = CreateConVar("sm_tabpanel_bots",     "1",    "Incluye bots sobrevivientes en la lista", 0, true, 0.0, true, 1.0);
	g_cvTitulo   = CreateConVar("sm_tabpanel_titulo",   "ClubCampestre", "Titulo del widget de info");
	AutoExecConfig(true, "cc_tabpanel");

	g_cvGamemode   = FindConVar("mp_gamemode");
	g_cvPillsDecay = FindConVar("pain_pills_decay_rate");

	g_cvInterval.AddChangeHook(OnIntervalChanged);
	g_cvFile.AddChangeHook(OnFileChanged);
	g_cvMMR.AddChangeHook(OnMMRChanged);

	HookEvent("round_start",    Event_RoundStart, EventHookMode_PostNoCopy);
	HookEvent("player_death",   Event_PlayerDeath);
	HookEvent("infected_death", Event_InfectedDeath);

	RegAdminCmd("sm_tabpanel_test", Cmd_Test, ADMFLAG_ROOT, "Escribe el JSON ahora y muestra la ruta");

	ActualizarRuta();
	ConectarDB();

	// Carga tardia: recargar MMR de los que ya estan dentro
	RecargarMMRTodos();

	ReiniciarTimer();
}

public void OnConfigsExecuted()
{
	ActualizarRuta();
	ReiniciarTimer();
}

public void OnIntervalChanged(ConVar cv, const char[] oldValue, const char[] newValue)
{
	ReiniciarTimer();
}

public void OnFileChanged(ConVar cv, const char[] oldValue, const char[] newValue)
{
	ActualizarRuta();
}

public void OnMMRChanged(ConVar cv, const char[] oldValue, const char[] newValue)
{
	RecargarMMRTodos();
}

void ActualizarRuta()
{
	char sRel[PLATFORM_MAX_PATH];
	g_cvFile.GetString(sRel, sizeof(sRel));
	BuildPath(Path_SM, g_sPath, sizeof(g_sPath), "%s", sRel);
	g_bErrorArchivo = false;
}

void ReiniciarTimer()
{
	delete g_hTimer;
	g_hTimer = CreateTimer(g_cvInterval.FloatValue, Timer_Escribir, _, TIMER_REPEAT);
}

public Action Timer_Escribir(Handle timer)
{
	if (g_cvEnable.BoolValue)
		EscribirJSON();
	return Plugin_Continue;
}

// ============================================================
// MMR (misma DB que cl4d2_mmr.sp)
// ============================================================
void ConectarDB()
{
	char sError[256];
	g_DB = SQLite_UseDatabase("l4d2_mmr", sError, sizeof(sError));
	if (g_DB == null)
		LogError("[TabPanel] No se pudo abrir la DB l4d2_mmr: %s", sError);
}

void RecargarMMRTodos()
{
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && IsClientAuthorized(i))
			CargarMMR(i);
	}
}

void CargarMMR(int client)
{
	g_bMMR[client] = false;
	g_iMMR[client] = 0;

	if (g_DB == null || !g_cvMMR.BoolValue)
		return;

	char sSteamID[64];
	if (!GetClientAuthId(client, AuthId_Steam2, sSteamID, sizeof(sSteamID)))
		return;

	char sEsc[160];
	if (!g_DB.Escape(sSteamID, sEsc, sizeof(sEsc)))
		return;

	char sQuery[256];
	Format(sQuery, sizeof(sQuery), "SELECT mmr FROM mmr_players WHERE steamid = '%s' LIMIT 1;", sEsc);
	g_DB.Query(CB_CargarMMR, sQuery, GetClientUserId(client));
}

public void CB_CargarMMR(Database db, DBResultSet results, const char[] error, any userid)
{
	int client = GetClientOfUserId(userid);
	if (client == 0)
		return;

	if (results == null)
	{
		LogError("[TabPanel] Error leyendo MMR: %s", error);
		return;
	}

	if (results.FetchRow())
	{
		g_iMMR[client] = results.FetchInt(0);
		g_bMMR[client] = true;
	}
}

public void OnClientPostAdminCheck(int client)
{
	g_iKillsSI[client] = 0;
	g_iKillsCI[client] = 0;
	if (!IsFakeClient(client))
		CargarMMR(client);
}

public void OnClientDisconnect(int client)
{
	g_bMMR[client]     = false;
	g_iMMR[client]     = 0;
	g_iKillsSI[client] = 0;
	g_iKillsCI[client] = 0;
}

// ============================================================
// EVENTOS
// ============================================================
public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	for (int i = 1; i <= MaxClients; i++)
	{
		g_iKillsSI[i] = 0;
		g_iKillsCI[i] = 0;
	}
	// El MMR cambia al terminar la campaña: se refresca cada ronda
	RecargarMMRTodos();
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	int victim   = GetClientOfUserId(event.GetInt("userid"));
	int attacker = GetClientOfUserId(event.GetInt("attacker"));

	// victim == 0 cuando muere un comun: eso lo cuenta infected_death
	if (victim == 0 || attacker == 0 || victim == attacker)
		return;
	if (!IsClientInGame(victim) || !IsClientInGame(attacker))
		return;

	if (GetClientTeam(attacker) == TEAM_SURVIVOR && GetClientTeam(victim) == TEAM_INFECTED)
		g_iKillsSI[attacker]++;
}

public void Event_InfectedDeath(Event event, const char[] name, bool dontBroadcast)
{
	int attacker = GetClientOfUserId(event.GetInt("attacker"));
	if (attacker == 0 || !IsClientInGame(attacker))
		return;

	if (GetClientTeam(attacker) == TEAM_SURVIVOR)
		g_iKillsCI[attacker]++;
}

// ============================================================
// COMANDO DE PRUEBA
// ============================================================
public Action Cmd_Test(int client, int args)
{
	ActualizarRuta();
	bool ok = EscribirJSON();
	ReplyToCommand(client, "[TabPanel] %s: %s (%d bytes)", ok ? "Escrito" : "ERROR al escribir", g_sPath, strlen(g_sOut));
	return Plugin_Handled;
}

// ============================================================
// JSON
// ============================================================
bool EscribirJSON()
{
	g_sSurv[0] = '\0';
	g_sInf[0]  = '\0';
	g_sTabS[0] = '\0';
	g_sTabI[0] = '\0';

	bool bPrimeroS = true;
	bool bPrimeroI = true;
	int  nSurv = 0, nInf = 0, nSpec = 0;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i))
			continue;

		int team = GetClientTeam(i);
		bool bot = IsFakeClient(i);

		if (team == TEAM_SURVIVOR)
		{
			if (bot && !g_cvBots.BoolValue)
				continue;
			AgregarSobreviviente(i, bot, bPrimeroS);
			bPrimeroS = false;
			nSurv++;
		}
		else if (team == TEAM_INFECTED)
		{
			// Bots infectados: solo el Tank vivo (los demas aparecen y desaparecen)
			if (bot && !(IsPlayerAlive(i) && ClaseZombie(i) == ZC_TANK))
				continue;
			AgregarInfectado(i, bot, bPrimeroI);
			bPrimeroI = false;
			nInf++;
		}
		else if (!bot)
		{
			nSpec++;
		}
	}

	int scoreS = 0, scoreI = 0;
	bool bVersus = EsVersus() && ObtenerPuntajes(scoreS, scoreI);

	char sMapa[64], sMapaEsc[160], sTitulo[64], sTituloEsc[160];
	GetCurrentMap(sMapa, sizeof(sMapa));
	JsonEscape(sMapa, sMapaEsc, sizeof(sMapaEsc));
	g_cvTitulo.GetString(sTitulo, sizeof(sTitulo));
	JsonEscape(sTitulo, sTituloEsc, sizeof(sTituloEsc));

	char sInfo[512], sTitS[64], sTitI[64];
	if (bVersus)
	{
		Format(sInfo, sizeof(sInfo),
			"{\"title\":\"%s\",\"value\":\"%d - %d\",\"sub\":\"Sobrev. - Infect. | %s | %d espect.\"}",
			sTituloEsc, scoreS, scoreI, sMapaEsc, nSpec);
		Format(sTitS, sizeof(sTitS), "Sobrevivientes | %d", scoreS);
		Format(sTitI, sizeof(sTitI), "Infectados | %d", scoreI);
	}
	else
	{
		Format(sInfo, sizeof(sInfo),
			"{\"title\":\"%s\",\"value\":\"%s\",\"sub\":\"%d sobrev. | %d infect. | %d espect.\"}",
			sTituloEsc, sMapaEsc, nSurv, nInf, nSpec);
		strcopy(sTitS, sizeof(sTitS), "Sobrevivientes");
		strcopy(sTitI, sizeof(sTitI), "Infectados");
	}

	// l4d2_tab: todo en numeros para el widget HTML con diseño
	// ("value" va solo para que un widget "Valor empujado" con esta clave muestre algo)
	Format(g_sOut, sizeof(g_sOut),
		"{\"ts\":%d,\"widgets\":{\"l4d2_info\":%s,\"l4d2_surv\":{\"title\":\"%s\",\"items\":[%s]},\"l4d2_inf\":{\"title\":\"%s\",\"items\":[%s]},\"l4d2_tab\":{\"value\":\"%s\",\"title\":\"%s\",\"map\":\"%s\",\"vs\":%d,\"ss\":%d,\"si\":%d,\"spec\":%d,\"surv\":[%s],\"inf\":[%s]}}}",
		GetTime(), sInfo, sTitS, g_sSurv, sTitI, g_sInf,
		sMapaEsc, sTituloEsc, sMapaEsc, bVersus ? 1 : 0, scoreS, scoreI, nSpec, g_sTabS, g_sTabI);

	File f = OpenFile(g_sPath, "w");
	if (f == null)
	{
		if (!g_bErrorArchivo)
		{
			LogError("[TabPanel] No se pudo escribir %s (existe la carpeta?)", g_sPath);
			g_bErrorArchivo = true;
		}
		return false;
	}
	f.WriteString(g_sOut, false);
	delete f;
	g_bErrorArchivo = false;
	return true;
}

void AgregarSobreviviente(int client, bool bot, bool primero)
{
	char sLabel[320], sValue[128], sLevel[8], sEstado[8];
	ArmarEtiqueta(client, bot, sLabel, sizeof(sLabel));

	int hpPerm = 0, hpTemp = 0;

	if (!IsPlayerAlive(client))
	{
		strcopy(sValue, sizeof(sValue), "Muerto");
		strcopy(sLevel, sizeof(sLevel), "error");
		strcopy(sEstado, sizeof(sEstado), "dead");
	}
	else if (GetEntProp(client, Prop_Send, "m_isHangingFromLedge") != 0)
	{
		hpPerm = GetClientHealth(client);
		strcopy(sValue, sizeof(sValue), "Colgado");
		strcopy(sLevel, sizeof(sLevel), "error");
		strcopy(sEstado, sizeof(sEstado), "ledge");
	}
	else if (GetEntProp(client, Prop_Send, "m_isIncapacitated") != 0)
	{
		hpPerm = GetClientHealth(client);
		Format(sValue, sizeof(sValue), "Incap %d hp", hpPerm);
		strcopy(sLevel, sizeof(sLevel), "error");
		strcopy(sEstado, sizeof(sEstado), "incap");
	}
	else
	{
		hpPerm = GetClientHealth(client);
		hpTemp = VidaTemporal(client);
		if (hpPerm + hpTemp > 100) hpTemp = 100 - hpPerm;
		if (hpTemp < 0) hpTemp = 0;
		int hp = hpPerm + hpTemp;
		Format(sValue, sizeof(sValue), "%d hp", hp);
		if (hp >= 40)      strcopy(sLevel, sizeof(sLevel), "ok");
		else if (hp >= 25) strcopy(sLevel, sizeof(sLevel), "warn");
		else               strcopy(sLevel, sizeof(sLevel), "error");
		strcopy(sEstado, sizeof(sEstado), "ok");
	}

	if (g_cvKills.BoolValue)
		Format(sValue, sizeof(sValue), "%s | %d SI | %d CI", sValue, g_iKillsSI[client], g_iKillsCI[client]);

	AgregarItem(g_sSurv, sizeof(g_sSurv), primero, sLabel, sValue, sLevel);

	// Version en numeros
	char sNom[MAX_NAME_LENGTH * 2 + 1], sDato[512];
	NombreEscapado(client, sNom, sizeof(sNom));
	Format(sDato, sizeof(sDato),
		"%s{\"n\":\"%s\",\"b\":%d,\"m\":%d,\"hp\":%d,\"t\":%d,\"st\":\"%s\",\"si\":%d,\"ci\":%d}",
		primero ? "" : ",", sNom, bot ? 1 : 0, ValorMMR(client, bot), hpPerm, hpTemp, sEstado,
		g_cvKills.BoolValue ? g_iKillsSI[client] : -1, g_cvKills.BoolValue ? g_iKillsCI[client] : -1);
	if (strlen(g_sTabS) + strlen(sDato) < sizeof(g_sTabS))
		StrCat(g_sTabS, sizeof(g_sTabS), sDato);
}

void AgregarInfectado(int client, bool bot, bool primero)
{
	char sLabel[320], sValue[128], sLevel[8];
	ArmarEtiqueta(client, bot, sLabel, sizeof(sLabel));

	int zc = ClaseZombie(client);
	char sClase[16];
	if (zc >= 1 && zc < sizeof(g_sClases))
		strcopy(sClase, sizeof(sClase), g_sClases[zc]);
	else
		strcopy(sClase, sizeof(sClase), "Infectado");

	char sEstado[8];
	int hp = 0, hpMax = 0;

	if (!IsPlayerAlive(client))
	{
		strcopy(sValue, sizeof(sValue), "Esperando spawn");
		sLevel[0] = '\0';
		strcopy(sEstado, sizeof(sEstado), "dead");
	}
	else if (GetEntProp(client, Prop_Send, "m_isGhost") != 0)
	{
		Format(sValue, sizeof(sValue), "%s (fantasma)", sClase);
		strcopy(sLevel, sizeof(sLevel), "warn");
		strcopy(sEstado, sizeof(sEstado), "ghost");
	}
	else
	{
		hp    = GetClientHealth(client);
		hpMax = GetEntProp(client, Prop_Data, "m_iMaxHealth");
		Format(sValue, sizeof(sValue), "%s | %d hp", sClase, hp);
		strcopy(sLevel, sizeof(sLevel), "ok");
		strcopy(sEstado, sizeof(sEstado), "alive");
	}

	AgregarItem(g_sInf, sizeof(g_sInf), primero, sLabel, sValue, sLevel);

	// Version en numeros
	char sNom[MAX_NAME_LENGTH * 2 + 1], sDato[512];
	NombreEscapado(client, sNom, sizeof(sNom));
	Format(sDato, sizeof(sDato),
		"%s{\"n\":\"%s\",\"b\":%d,\"m\":%d,\"z\":%d,\"c\":\"%s\",\"hp\":%d,\"mx\":%d,\"st\":\"%s\"}",
		primero ? "" : ",", sNom, bot ? 1 : 0, ValorMMR(client, bot), zc, sClase, hp, hpMax, sEstado);
	if (strlen(g_sTabI) + strlen(sDato) < sizeof(g_sTabI))
		StrCat(g_sTabI, sizeof(g_sTabI), sDato);
}

void NombreEscapado(int client, char[] sOut, int maxlen)
{
	char sName[MAX_NAME_LENGTH];
	GetClientName(client, sName, sizeof(sName));
	JsonEscape(sName, sOut, maxlen);
}

// -2 = no mostrar (bot o MMR desactivado), -1 = sin registro (nuevo)
int ValorMMR(int client, bool bot)
{
	if (bot || !g_cvMMR.BoolValue)
		return -2;
	return g_bMMR[client] ? g_iMMR[client] : -1;
}

void ArmarEtiqueta(int client, bool bot, char[] sLabel, int maxlen)
{
	char sName[MAX_NAME_LENGTH], sEsc[MAX_NAME_LENGTH * 2 + 1];
	GetClientName(client, sName, sizeof(sName));
	JsonEscape(sName, sEsc, sizeof(sEsc));

	if (bot)
		Format(sLabel, maxlen, "%s (BOT)", sEsc);
	else if (!g_cvMMR.BoolValue)
		strcopy(sLabel, maxlen, sEsc);
	else if (g_bMMR[client])
		Format(sLabel, maxlen, "%s [%d]", sEsc, g_iMMR[client]);
	else
		Format(sLabel, maxlen, "%s [nuevo]", sEsc);
}

void AgregarItem(char[] buffer, int maxlen, bool primero, const char[] label, const char[] value, const char[] level)
{
	char sItem[600];
	if (level[0] != '\0')
		Format(sItem, sizeof(sItem), "%s{\"label\":\"%s\",\"value\":\"%s\",\"level\":\"%s\"}", primero ? "" : ",", label, value, level);
	else
		Format(sItem, sizeof(sItem), "%s{\"label\":\"%s\",\"value\":\"%s\"}", primero ? "" : ",", label, value);

	// Si no entra completo no se agrega (evita JSON cortado)
	if (strlen(buffer) + strlen(sItem) < maxlen)
		StrCat(buffer, maxlen, sItem);
}

// ============================================================
// UTILIDADES
// ============================================================
int ClaseZombie(int client)
{
	return GetEntProp(client, Prop_Send, "m_zombieClass");
}

int VidaTemporal(int client)
{
	float fBuffer = GetEntPropFloat(client, Prop_Send, "m_healthBuffer");
	float fTime   = GetEntPropFloat(client, Prop_Send, "m_healthBufferTime");
	float fDecay  = (g_cvPillsDecay != null) ? g_cvPillsDecay.FloatValue : 0.27;
	float fTemp   = fBuffer - (GetGameTime() - fTime) * fDecay;
	return (fTemp > 0.0) ? RoundToFloor(fTemp) : 0;
}

bool EsVersus()
{
	if (g_cvGamemode == null)
		return false;
	char sModo[32];
	g_cvGamemode.GetString(sModo, sizeof(sModo));
	return (StrContains(sModo, "versus", false) != -1 || StrEqual(sModo, "mutation12", false));
}

// m_iCampaignScore usa equipos logicos: si m_bAreTeamsFlipped, el slot 1 es el survivor actual
bool ObtenerPuntajes(int &scoreS, int &scoreI)
{
	int ent = FindEntityByClassname(-1, "terror_gamerules");
	if (ent == -1)
		return false;
	if (!HasEntProp(ent, Prop_Send, "m_iCampaignScore") || !HasEntProp(ent, Prop_Send, "m_bAreTeamsFlipped"))
		return false;

	bool flipped = GetEntProp(ent, Prop_Send, "m_bAreTeamsFlipped") != 0;
	int a = GetEntProp(ent, Prop_Send, "m_iCampaignScore", _, 0);
	int b = GetEntProp(ent, Prop_Send, "m_iCampaignScore", _, 1);
	scoreS = flipped ? b : a;
	scoreI = flipped ? a : b;
	return true;
}

// Escapa comillas y barras; quita caracteres de control. Respeta UTF-8.
void JsonEscape(const char[] input, char[] output, int maxlen)
{
	int j = 0;
	for (int i = 0; input[i] != '\0'; i++)
	{
		int c = input[i] & 0xFF;
		if (c < 0x20)
			continue;

		if (c == '"' || c == '\\')
		{
			if (j + 2 >= maxlen) break;
			output[j++] = '\\';
			output[j++] = input[i];
		}
		else
		{
			if (j + 1 >= maxlen) break;
			output[j++] = input[i];
		}
	}
	output[j] = '\0';
}
