#pragma semicolon 1
#pragma newdecls required

/*
 * Flovogl Item Bonus
 *
 * Design: Softzao. Code written with Claude (Anthropic), based on Softzao's design.
 *
 * When a team pours the last can, each pain pill / adrenaline held by a living
 * survivor takes l4d2_scavenge_item_bonus seconds off that team's final time.
 *
 * Works alongside scavenge_quick_end (Scavogl) without modifying it:
 * in a second half where the first team poured every can, quick end's only job is
 * the "ran past the first team's time" cut-off. That cut-off would stop the second
 * team before their own leftover items count, so for that half this plugin turns
 * quick end off and runs the cut-off itself, extended by the second team's
 * current potential bonus. Quick end is restored when the half ends.
 */

#include <sourcemod>
#include <sdktools>
#include <left4dhooks>
#include <colors>


#define ITEM_BONUS_PILLS		(1 << 0)
#define ITEM_BONUS_ADRENALINE	(1 << 1)

#define ANNOUNCE_DELAY			0.5		// wait between "<player> used heal" and the time line

ConVar
	g_cvarBonus,
	g_cvarBonusTypes,
	g_cvarSound,
	g_cvarQuickEnd;		// l4d2_enable_scavenge_quick_end (from scavenge_quick_end)

bool
	g_bInRound,
	g_bBonusApplied,		// bonus already applied this half
	g_bOwnDeadline,			// we are running the cut-off this half
	g_bQuickEndDisabled;	// we switched quick end off and must restore it

float
	g_flBaseDeadline;		// game time the second team passes the first team's (adjusted) time

int
	g_iQuickEndOldValue,
	g_iLastCount,			// team's held-med count at the last check
	g_iPickupCount,			// meds picked up in the current pickup window
	g_iPickupUserId;		// first picker in the current pickup window

Handle
	g_hPickupTimer,			// groups pickups that happen together (e.g. starting items)
	g_hTimeLineTimer;		// the delayed "Time bonus / Time to beat" line

public Plugin myinfo =
{
	name		= "[L4D2] Flovogl Item Bonus",
	author		= "Softzao",
	description = "Leftover pills/adrenaline reduce the final time of a team that pours every can.",
	version		= "1.2.0",
	url			= "https://github.com/Softzao/Flovogl"
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	if (GetEngineVersion() != Engine_Left4Dead2)
	{
		strcopy(error, err_max, "Plugin supports Left 4 Dead 2 only!");
		return APLRes_SilentFailure;
	}
	return APLRes_Success;
}

public void OnPluginStart()
{
	LoadTranslation("flovogl_item_bonus.phrases");

	g_cvarBonus		 = CreateConVar("l4d2_scavenge_item_bonus", "5.0", "Seconds taken off a team's final time for each healing item held by living survivors when they pour the last can. 0 = off", FCVAR_NOTIFY, true, 0.0);
	g_cvarBonusTypes = CreateConVar("l4d2_scavenge_item_bonus_types", "3", "Items that count for the bonus: 1 = pain pills, 2 = adrenaline, 3 = both", FCVAR_NOTIFY, true, 1.0, true, 3.0);
	g_cvarSound		 = CreateConVar("l4d2_scavenge_item_bonus_sound", "ui/littlereward.wav", "Sound played to everyone on med announcements. Empty = no sound");

	HookEvent("scavenge_round_start", Event_ScavRoundStart, EventHookMode_PostNoCopy);
	HookEvent("scavenge_round_finished", Event_ScavRoundEnd, EventHookMode_PostNoCopy);
	HookEvent("scavenge_match_finished", Event_ScavRoundEnd, EventHookMode_PostNoCopy);
	HookEvent("round_end", Event_ScavRoundEnd, EventHookMode_PostNoCopy);
	HookEvent("pills_used", Event_PillsUsed);
	HookEvent("adrenaline_used", Event_AdrenalineUsed);
	HookEvent("item_pickup", Event_ItemPickup);
	HookEvent("player_death", Event_PlayerDeath);

	RegConsoleCmd("sm_bonus", Cmd_Bonus, "Shows how many healing items your team holds and what they are worth.");
}

public void OnAllPluginsLoaded()
{
	g_cvarQuickEnd = FindConVar("l4d2_enable_scavenge_quick_end");
}

public void OnPluginEnd()
{
	RestoreQuickEnd();
}

public void OnMapStart()
{
	PrecacheAnnounceSound();
}

public void OnMapEnd()
{
	ResetHalf();
}

/*****************************************************************
			C O M M A N D S
*****************************************************************/

public Action Cmd_Bonus(int client, int args)
{
	float flPerItem = g_cvarBonus.FloatValue;
	if (flPerItem <= 0.0 || !L4D2_IsScavengeMode())
		return Plugin_Handled;

	int iItems = CountHeldHealItems();
	CReplyToCommand(client, "%t %t", "Tag", "ItemBonusHeld", iItems, flPerItem * float(iItems));
	return Plugin_Handled;
}

/*****************************************************************
			E V E N T S
*****************************************************************/

public void Event_ScavRoundStart(Event hEvent, const char[] name, bool dontBroadcast)
{
	ResetHalf();
	g_bInRound = true;
	RequestFrame(Frame_UpdateBaseline);

	bool bSecondHalf = !hEvent.GetBool("firsthalf");
	if (!bSecondHalf || g_cvarBonus.FloatValue <= 0.0)
		return;

	int iGoal = GameRules_GetProp("m_nScavengeItemsGoal");
	if (GetScavengeTeamScore(3) != iGoal)
		return;

	// First team poured every can. Their stored duration already includes their bonus.
	g_flBaseDeadline = GameRules_GetPropFloat("m_flRoundStartTime") + GetScavengeRoundDuration(3);
	g_bOwnDeadline	 = true;

	// Take over quick end's cut-off for this half.
	if (g_cvarQuickEnd == null)
		g_cvarQuickEnd = FindConVar("l4d2_enable_scavenge_quick_end");

	if (g_cvarQuickEnd != null && !g_bQuickEndDisabled)
	{
		g_iQuickEndOldValue = g_cvarQuickEnd.IntValue;
		g_cvarQuickEnd.SetInt(0, false, false);
		g_bQuickEndDisabled = true;
	}
}

public void Event_ScavRoundEnd(Event hEvent, const char[] name, bool dontBroadcast)
{
	ResetHalf();
}

public void Event_PillsUsed(Event hEvent, const char[] name, bool dontBroadcast)
{
	if (g_cvarBonusTypes.IntValue & ITEM_BONUS_PILLS)
		RequestFrame(Frame_ItemUsed, hEvent.GetInt("userid"));
}

public void Event_AdrenalineUsed(Event hEvent, const char[] name, bool dontBroadcast)
{
	if (g_cvarBonusTypes.IntValue & ITEM_BONUS_ADRENALINE)
		RequestFrame(Frame_ItemUsed, hEvent.GetInt("userid"));
}

public void Event_ItemPickup(Event hEvent, const char[] name, bool dontBroadcast)
{
	char sItem[32];
	hEvent.GetString("item", sItem, sizeof(sItem));

	int iTypes = g_cvarBonusTypes.IntValue;
	if (((iTypes & ITEM_BONUS_PILLS) && StrEqual(sItem, "pain_pills"))
		|| ((iTypes & ITEM_BONUS_ADRENALINE) && StrEqual(sItem, "adrenaline")))
	{
		RequestFrame(Frame_ItemPickedUp, hEvent.GetInt("userid"));
	}
}

public void Event_PlayerDeath(Event hEvent, const char[] name, bool dontBroadcast)
{
	// A dead survivor's meds stop counting; keep the baseline in step so later pickups compare correctly.
	RequestFrame(Frame_UpdateBaseline);
}

void Frame_UpdateBaseline()
{
	g_iLastCount = CountHeldHealItems();
}

/**
 * One frame after a counted med is used (so it is gone from the inventory).
 * "[!] <player> used heal", sound, then the time line after ANNOUNCE_DELAY.
 */
void Frame_ItemUsed(any userid)
{
	if (!AnnouncementsActive())
		return;

	g_iLastCount = CountHeldHealItems();

	int client = GetClientOfUserId(userid);
	if (client > 0 && IsClientInGame(client))
		CPrintToChatAll("%t %t", "Tag", "MedUsed", client);

	PlayAnnounceSound();
	ScheduleTimeLine();
}

/**
 * One frame after a counted med is picked up. Only counts if the team now holds
 * more meds than before, so passing a med to a teammate stays silent.
 * Pickups within ANNOUNCE_DELAY of each other are grouped into one line.
 */
void Frame_ItemPickedUp(any userid)
{
	if (!AnnouncementsActive())
		return;

	int iCount = CountHeldHealItems();
	if (iCount <= g_iLastCount)
	{
		g_iLastCount = iCount;
		return;
	}

	g_iPickupCount += iCount - g_iLastCount;
	g_iLastCount = iCount;

	if (g_iPickupUserId == 0)
		g_iPickupUserId = userid;

	if (g_hPickupTimer == null)
		g_hPickupTimer = CreateTimer(ANNOUNCE_DELAY, Timer_PickupWindow);
}

Action Timer_PickupWindow(Handle timer)
{
	g_hPickupTimer = null;

	int iPicked = g_iPickupCount;
	int client	= GetClientOfUserId(g_iPickupUserId);
	g_iPickupCount	= 0;
	g_iPickupUserId = 0;

	if (!AnnouncementsActive() || iPicked <= 0)
		return Plugin_Stop;

	if (iPicked == 1 && client > 0 && IsClientInGame(client))
		CPrintToChatAll("%t %t", "Tag", "MedPickedUp", client);
	else
		CPrintToChatAll("%t %t", "Tag", "MedsPickedUp", iPicked);

	PlayAnnounceSound();
	ScheduleTimeLine();
	return Plugin_Stop;
}

void ScheduleTimeLine()
{
	if (g_hTimeLineTimer == null)
		g_hTimeLineTimer = CreateTimer(ANNOUNCE_DELAY, Timer_TimeLine);
}

/**
 * "[!] Time to beat = m:ss.ss" for a second-half team chasing a full first half,
 * "[!] Time bonus = -Xs" for everyone else. Counted fresh when it prints.
 */
Action Timer_TimeLine(Handle timer)
{
	g_hTimeLineTimer = null;

	if (!AnnouncementsActive())
		return Plugin_Stop;

	float flBonus = g_cvarBonus.FloatValue * float(CountHeldHealItems());

	if (g_bOwnDeadline)
	{
		float flLimit = g_flBaseDeadline - GameRules_GetPropFloat("m_flRoundStartTime") + flBonus;
		if (flLimit < 0.0)
			flLimit = 0.0;

		int	  iMinutes	= RoundToFloor(flLimit) / 60;
		float flSeconds = flLimit - 60.0 * float(iMinutes);
		CPrintToChatAll("%t %t", "Tag", "TimeToBeat", iMinutes, flSeconds);
	}
	else
	{
		CPrintToChatAll("%t %t", "Tag", "TimeBonus", flBonus);
	}

	return Plugin_Stop;
}

bool AnnouncementsActive()
{
	return g_bInRound && !g_bBonusApplied && g_cvarBonus.FloatValue > 0.0;
}

void PrecacheAnnounceSound()
{
	char sSound[PLATFORM_MAX_PATH];
	g_cvarSound.GetString(sSound, sizeof(sSound));
	if (sSound[0] != '\0')
		PrecacheSound(sSound, true);
}

void PlayAnnounceSound()
{
	char sSound[PLATFORM_MAX_PATH];
	g_cvarSound.GetString(sSound, sizeof(sSound));
	if (sSound[0] == '\0')
		return;

	PrecacheSound(sSound, true);	// cheap if already precached; covers the sound cvar changing mid-map

	EmitSoundToAll(sSound);
}

/**
 * Runs just before a pour is added to the score. When this pour fills the
 * generator, the leftover items are counted and the round start time is moved
 * forward by the bonus, so the duration the game records and compares is the
 * adjusted one.
 */
public Action L4D2_CGasCan_ActionComplete(int client, int gascan, int nozzle)
{
	if (!g_bInRound || g_bBonusApplied)
		return Plugin_Continue;

	float flPerItem = g_cvarBonus.FloatValue;
	if (flPerItem <= 0.0)
		return Plugin_Continue;

	if (GetScavengeTeamScore(2) + 1 < GameRules_GetProp("m_nScavengeItemsGoal"))
		return Plugin_Continue;

	g_bBonusApplied = true;

	int iItems = CountHeldHealItems();
	if (iItems == 0)
		return Plugin_Continue;

	float flBonus	 = flPerItem * float(iItems);
	float flNewStart = GameRules_GetPropFloat("m_flRoundStartTime") + flBonus;
	GameRules_SetPropFloat("m_flRoundStartTime", flNewStart);

	float flAdjusted = GetGameTime() - flNewStart;
	if (flAdjusted < 0.0)
		flAdjusted = 0.0;

	int	  iMinutes	= RoundToFloor(flAdjusted) / 60;
	float flSeconds = flAdjusted - 60.0 * float(iMinutes);
	CPrintToChatAll("%t %t", "Tag", "ItemBonus", iItems, flBonus, iMinutes, flSeconds);

	return Plugin_Continue;
}

/**
 * The second-half cut-off, replacing quick end's for halves where the
 * first team poured every can. Extended by the second team's current potential bonus.
 */
public void OnGameFrame()
{
	if (!g_bOwnDeadline || g_bBonusApplied)
		return;

	float flNow = GetGameTime();
	if (flNow <= g_flBaseDeadline)
		return;

	if (flNow <= g_flBaseDeadline + g_cvarBonus.FloatValue * float(CountHeldHealItems()))
		return;

	g_bOwnDeadline = false;
	EndRound();
	CPrintToChatAll("%t %t", "Tag", "RoundEndTime");
}

void EndRound()
{
	int iOldFlags = GetCommandFlags("scenario_end");
	SetCommandFlags("scenario_end", iOldFlags & ~(FCVAR_CHEAT | FCVAR_DEVELOPMENTONLY));
	ServerCommand("scenario_end");
	ServerExecute();
	SetCommandFlags("scenario_end", iOldFlags);
}

/*****************************************************************
			H E L P E R S
*****************************************************************/

void ResetHalf()
{
	delete g_hPickupTimer;
	delete g_hTimeLineTimer;
	g_iPickupCount	 = 0;
	g_iPickupUserId	 = 0;
	g_iLastCount	 = 0;

	g_bInRound		 = false;
	g_bBonusApplied	 = false;
	g_bOwnDeadline	 = false;
	g_flBaseDeadline = 0.0;
	RestoreQuickEnd();
}

void RestoreQuickEnd()
{
	if (!g_bQuickEndDisabled)
		return;

	if (g_cvarQuickEnd != null)
		g_cvarQuickEnd.SetInt(g_iQuickEndOldValue, false, false);

	g_bQuickEndDisabled = false;
}

/**
 * Counts pain pills / adrenaline (per l4d2_scavenge_item_bonus_types)
 * held by living survivors.
 */
int CountHeldHealItems()
{
	int	 iTypes = g_cvarBonusTypes.IntValue;
	int	 iCount = 0;
	char sClass[32];

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i) || GetClientTeam(i) != 2 || !IsPlayerAlive(i))
			continue;

		int iItem = GetPlayerWeaponSlot(i, 4);	  // pills/adrenaline slot
		if (iItem == -1 || !IsValidEdict(iItem))
			continue;

		GetEdictClassname(iItem, sClass, sizeof(sClass));
		if ((iTypes & ITEM_BONUS_PILLS) && StrEqual(sClass, "weapon_pain_pills"))
			iCount++;
		else if ((iTypes & ITEM_BONUS_ADRENALINE) && StrEqual(sClass, "weapon_adrenaline"))
			iCount++;
	}

	return iCount;
}

/**
 * Team score this round. team: 2 = survivors, 3 = infected.
 */
int GetScavengeTeamScore(int team)
{
	int iIndex = TeamNumberToTeamIndex(team);
	if (iIndex == -1)
		return -1;

	int iRound = GameRules_GetProp("m_nRoundNumber");
	if (iRound <= 0 || iRound > 5)
		iRound = 1;

	return GameRules_GetProp("m_iScavengeTeamScore", _, (2 * (iRound - 1)) + iIndex);
}

/**
 * Recorded round duration. team: 2 = survivors, 3 = infected.
 */
float GetScavengeRoundDuration(int team)
{
	int iIndex = TeamNumberToTeamIndex(team);
	if (iIndex == -1)
		return -1.0;

	return GameRules_GetPropFloat("m_flRoundDuration", iIndex);
}

/**
 * Converts team 2/3 to the 0/1 index used by the scavenge gamerules arrays.
 */
int TeamNumberToTeamIndex(int team)
{
	if (team != 2 && team != 3)
		return -1;

	if (GameRules_GetProp("m_bAreTeamsFlipped", 1))
		++team;

	return team % 2;
}

void LoadTranslation(const char[] translation)
{
	char sPath[PLATFORM_MAX_PATH], sName[64];

	Format(sName, sizeof(sName), "translations/%s.txt", translation);
	BuildPath(Path_SM, sPath, sizeof(sPath), sName);
	if (!FileExists(sPath))
		SetFailState("Missing translation file %s.txt", translation);

	LoadTranslations(translation);
}
