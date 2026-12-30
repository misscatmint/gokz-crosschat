#include <sourcemod>
#include <sourcemod-colors>
// SourceMod drops the timers of a plugin while one it requires is unloaded,
// which would end the checks for new messages.
#undef REQUIRE_PLUGIN
#include <gokz/core>
#include <gokz/localdb>
#include <gokz/localranks>
#include <gokz/chat>
#include <gokz/jumpstats>
#include <gokz/globalbroadcast>

#pragma semicolon 1
#pragma newdecls required

#if !defined PLUGIN_VERSION
#define PLUGIN_VERSION "dev"
#endif

#define POLL_INTERVAL  1.0
#define RETRY_INTERVAL 10.0
#define REJOIN_TIME    120.0
#define LINE_MAX       256

public Plugin myinfo = {
    name = "GOKZ Cross-Server Chat", author = "catmint",
    description = "Shares chat, joins, runs and jumpstats between servers",
    version = PLUGIN_VERSION,
    url = "https://github.com/misscatmint/gokz-crosschat/"
};

// Stored in the database, so new types go at the end.
enum {
    Message_Chat,
    Message_Say,
    Message_Map,
    Message_Time,
    Message_Record,
    Message_Jumpstat,
    Message_TopTime,
    Message_Join,
    Message_Leave,
    MESSAGE_COUNT
};

// clang-format off: it doesn't know enum structs.
enum struct Message {
    int type;
    char name[MAX_NAME_LENGTH];
    char text[LINE_MAX]; // Chat line, admin's message or reason for leaving
    char map[64];
    int course;
    int mode;
    int runTime; // Milliseconds
    int timeType;
    bool firstTime;
    int pbDiff; // Milliseconds, negative when the run beat the PB
    int rank;
    int maxRank;
    int rankOverall; // Global rank among all runs, 0 when too low
    int recordType;
    int jumpType;
    int jumpTier;
    float distance;
}

enum struct Player {
    int account; // Steam account ID
    char name[MAX_NAME_LENGTH];
    char reason[128]; // For leaving, set when they left at a map change
}
// clang-format on

char gC_CreateTable[] = "\
CREATE TABLE IF NOT EXISTS CrossChat ( \
    id           INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, \
    sender       BIGINT UNSIGNED NOT NULL, \
    prefix       VARCHAR(255) NOT NULL, \
    type         TINYINT UNSIGNED NOT NULL, \
    name         VARCHAR(255) NOT NULL, \
    text         VARCHAR(255) NOT NULL, \
    map          VARCHAR(255) NOT NULL, \
    course       INT UNSIGNED NOT NULL, \
    mode         TINYINT UNSIGNED NOT NULL, \
    run_time     INT UNSIGNED NOT NULL, \
    time_type    TINYINT UNSIGNED NOT NULL, \
    first_time   BOOLEAN NOT NULL, \
    pb_diff      INT NOT NULL, \
    pb_rank      INT UNSIGNED NOT NULL, \
    max_rank     INT UNSIGNED NOT NULL, \
    rank_overall INT UNSIGNED NOT NULL, \
    record_type  TINYINT UNSIGNED NOT NULL, \
    jump_type    TINYINT UNSIGNED NOT NULL, \
    jump_tier    TINYINT UNSIGNED NOT NULL, \
    distance     FLOAT NOT NULL, \
    created      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP, \
    KEY (created) \
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4";

char gC_SelectStart[] = "\
SELECT UUID_SHORT(), COALESCE(MAX(id), 0) \
FROM CrossChat";

char gC_SelectNew[] = "\
SELECT id, prefix, type, name, text, map, course, mode, run_time, time_type, \
    first_time, pb_diff, pb_rank, max_rank, rank_overall, record_type, \
    jump_type, jump_tier, distance \
FROM CrossChat \
WHERE id > %d AND sender != %s AND created > NOW() - INTERVAL 30 SECOND \
ORDER BY id";

char gC_Insert[] = "\
INSERT INTO CrossChat \
    (sender, prefix, type, name, text, map, course, mode, run_time, time_type, \
     first_time, pb_diff, pb_rank, max_rank, rank_overall, record_type, \
     jump_type, jump_tier, distance) \
VALUES (%s, '%s', %d, '%s', '%s', '%s', %d, %d, %d, %d, %d, %d, %d, %d, %d, %d, \
     %d, %d, %f)";

char gC_DeleteOld[] = "\
DELETE FROM CrossChat \
WHERE created < NOW() - INTERVAL 1 DAY";

ConVar gCV_sm_show_activity;
ConVar gCV_gokz_chat_prefix;
ConVar gCV_gokz_crosschat_min_jump_tier;
Database gH_DB;
// Marks the rows this plugin sent. Empty until the database is ready, and kept
// as text since it doesn't fit in a cell.
char gC_Sender[24];
int gI_LastID;
ArrayList gA_Players;  // Everyone whose join was sent, but not their leave
Handle gH_RejoinTimer; // Runs while players can be rejoining on a new map

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error,
                             int err_max) {
    // GOKZ's headers don't, since that would change every plugin using them.
    MarkNativeAsOptional("GOKZ_LR_BroadcastTime");
    MarkNativeAsOptional("GOKZ_LR_BroadcastRecord");
    MarkNativeAsOptional("GOKZ_JS_GetDistanceTier");
    MarkNativeAsOptional("GOKZ_JS_BroadcastJumpstat");
    return APLRes_Success;
}

public void OnPluginStart() {
    LoadTranslations("common.phrases");
    LoadTranslations("gokz-crosschat.phrases");
    gCV_sm_show_activity = FindConVar("sm_show_activity");
    gCV_gokz_crosschat_min_jump_tier = CreateConVar(
        "gokz_crosschat_min_jump_tier", "5",
        "Lowest jumpstat tier to send, 0 = none, 1 = Meh to 6 = Wrecker", _,
        true, 0.0, true, 6.0);
    AutoExecConfig(true, "gokz-crosschat", "sourcemod/gokz");

    gA_Players = new ArrayList(sizeof(Player));
    for (int client = 1; client <= MaxClients; client++)
        if (IsClientInGame(client))
            AddPlayer(client);
    HookEvent("player_disconnect", OnPlayerDisconnect);
    AddCommandListener(OnChangeMap, "changelevel");
    AddCommandListener(OnChangeMap, "map");
    Connect();
}

public void OnAllPluginsLoaded() {
    gCV_gokz_chat_prefix = FindConVar("gokz_chat_prefix");
}

public void OnMapStart() {
    if (IsReady())
        gH_DB.Query(OnWritten, gC_DeleteOld);
}

public void OnClientPutInServer(int client) {
    if (!AddPlayer(client))
        return;

    Message message;
    message.type = Message_Join;
    GetPlainName(client, message.name, sizeof(message.name));
    Send(message);
}

void OnPlayerDisconnect(Event event, const char[] name, bool dontBroadcast) {
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client == 0)
        return;

    int index =
        gA_Players.FindValue(GetSteamAccountID(client, false), Player::account);
    if (index == -1)
        return;

    Player player;
    gA_Players.GetArray(index, player);
    GetPlainName(client, player.name, sizeof(player.name));
    event.GetString("reason", player.reason, sizeof(player.reason));
    Color_StripFromChatText(player.reason, player.reason,
                            sizeof(player.reason));
    gA_Players.SetArray(index, player);
    if (gH_RejoinTimer == null)
        SendLeave(index);
}

// Players can reconnect at a map change, since some servers make them do it to
// avoid a crash. That shouldn't show as everyone leaving and joining.
Action OnChangeMap(int client, const char[] command, int argc) {
    if (client == 0) {
        delete gH_RejoinTimer;
        gH_RejoinTimer = CreateTimer(REJOIN_TIME, Timer_Rejoin);
    }
    return Plugin_Continue;
}

void Timer_Rejoin(Handle timer) {
    gH_RejoinTimer = null;

    Player player;
    for (int i = gA_Players.Length - 1; i >= 0; i--) {
        gA_Players.GetArray(i, player);
        if (!IsPlayerConnected(player.account))
            SendLeave(i);
    }
}

/**
 * Sends a leave and forgets the player.
 *
 * @param index    Index in gA_Players.
 */
void SendLeave(int index) {
    Player player;
    gA_Players.GetArray(index, player);
    gA_Players.Erase(index);

    Message message;
    message.type = Message_Leave;
    message.name = player.name;
    strcopy(message.text, sizeof(message.text), player.reason);
    Send(message);
}

bool IsPlayerConnected(int account) {
    for (int client = 1; client <= MaxClients; client++)
        if (IsClientConnected(client) && !IsFakeClient(client) &&
            GetSteamAccountID(client, false) == account)
            return true;
    return false;
}

/**
 * Remembers a player who joined.
 *
 * @param client    Client index.
 * @return          Whether the player is new here, false for bots and for
 *                  players who were here before a map change.
 */
bool AddPlayer(int client) {
    if (IsFakeClient(client))
        return false;

    Player player;
    // Steam may not have confirmed the ID yet, which is fine for this.
    player.account = GetSteamAccountID(client, false);
    if (player.account == 0 ||
        gA_Players.FindValue(player.account, Player::account) != -1)
        return false;

    GetPlainName(client, player.name, sizeof(player.name));
    gA_Players.PushArray(player);
    return true;
}

public Action OnLogAction(Handle source, Identity ident, int client, int target,
                          const char[] message) {
    if (client < 0)
        return Plugin_Continue;

    char start[256];
    int length = FormatEx(start, sizeof(start),
                          "\"%L\" triggered sm_say (text ", client);
    if (strncmp(message, start, length) == 0) {
        Message say;
        say.type = Message_Say;
        GetShownName(client, say.name, sizeof(say.name));
        strcopy(say.text, sizeof(say.text), message[length]);
        say.text[strlen(say.text) - 1] = '\0'; // Closing parenthesis
        Send(say);
        return Plugin_Continue;
    }

    length = FormatEx(start, sizeof(start), "\"%L\" changed map to \"", client);
    if (strncmp(message, start, length) == 0) {
        Message change;
        change.type = Message_Map;
        GetShownName(client, change.name, sizeof(change.name));
        SplitString(message[length], "\"", change.map, sizeof(change.map));
        GetMapDisplayName(change.map, change.map, sizeof(change.map));
        Send(change);
    }
    return Plugin_Continue;
}

public void GOKZ_CH_OnChatMessage(int client, const char[] message,
                                  const char[] line) {
    if (message[0] == '!' || message[0] == '/')
        return;

    Message chat;
    chat.type = Message_Chat;
    strcopy(chat.text, sizeof(chat.text), line);
    Send(chat);
}

public void GOKZ_LR_OnTimeProcessed(int client, int steamID, int mapID,
                                    int course, int mode, int style,
                                    float runTime, int teleportsUsed,
                                    bool firstTime, float pbDiff, int rank,
                                    int maxRank, bool firstTimePro,
                                    float pbDiffPro, int rankPro,
                                    int maxRankPro) {
    if (mapID != GOKZ_DB_GetCurrentMapID())
        return;

    Message message;
    message.type = Message_Time;
    GetPlainName(client, message.name, sizeof(message.name));
    GetCurrentMapDisplayName(message.map, sizeof(message.map));
    message.course = course;
    message.mode = mode;
    message.runTime = GOKZ_DB_TimeFloatToInt(runTime);
    if (teleportsUsed == 0) {
        message.timeType = TimeType_Pro;
        message.firstTime = firstTimePro;
        message.pbDiff = GOKZ_DB_TimeFloatToInt(pbDiffPro);
        message.rank = rankPro;
        message.maxRank = maxRankPro;
    } else {
        message.timeType = TimeType_Nub;
        message.firstTime = firstTime;
        message.pbDiff = GOKZ_DB_TimeFloatToInt(pbDiff);
        message.rank = rank;
        message.maxRank = maxRank;
    }
    Send(message);
}

public void GOKZ_LR_OnNewRecord(int client, int steamID, int mapID, int course,
                                int mode, int style, int recordType,
                                float pbDiff, int teleportsUsed) {
    if (mapID != GOKZ_DB_GetCurrentMapID())
        return;

    Message message;
    message.type = Message_Record;
    GetPlainName(client, message.name, sizeof(message.name));
    GetCurrentMapDisplayName(message.map, sizeof(message.map));
    message.course = course;
    message.mode = mode;
    message.recordType = recordType;
    Send(message);
}

// Declared in gokz/global.inc, which needs the GlobalAPI headers.
public void GOKZ_GL_OnNewTopTime(int client, int course, int mode, int timeType,
                                 int rank, int rankOverall, float runTime,
                                 const char[] mapName) {
    Message message;
    message.type = Message_TopTime;
    GetPlainName(client, message.name, sizeof(message.name));
    message.course = course;
    message.mode = mode;
    message.timeType = timeType;
    message.rank = rank;
    message.rankOverall = rankOverall;
    Send(message);
}

public void GOKZ_JS_OnLanding(Jump jump) {
    SendJumpstat(jump);
}

// GOKZ calls this one instead for players with "Jumpstats Always" on.
public void GOKZ_JS_OnJumpstatAlways(Jump jump) {
    SendJumpstat(jump);
}

void SendJumpstat(const Jump jump) {
    int minTier = gCV_gokz_crosschat_min_jump_tier.IntValue;
    if (minTier == DistanceTier_None ||
        !IsNativeAvailable("GOKZ_JS_GetDistanceTier"))
        return;

    int mode = GOKZ_GetCoreOption(jump.jumper, Option_Mode);
    int tier =
        GOKZ_JS_GetDistanceTier(jump.type, mode, jump.distance, jump.offset);
    if (tier < minTier)
        return;

    Message message;
    message.type = Message_Jumpstat;
    GetPlainName(jump.jumper, message.name, sizeof(message.name));
    message.mode = mode;
    message.jumpType = jump.originalType;
    message.jumpTier = tier;
    message.distance = jump.distance;
    Send(message);
}

void GetPlainName(int client, char[] name, int maxlength) {
    GetClientName(client, name, maxlength);
    Color_StripFromChatText(name, name, maxlength);
}

/**
 * Gets the name SourceMod shows players without admin access for whoever used
 * an admin command.
 *
 * @param client      Client index, or 0 for the server console.
 * @param name        Buffer for the name.
 * @param maxlength   Size of the buffer.
 */
void GetShownName(int client, char[] name, int maxlength) {
    bool showName = (gCV_sm_show_activity.IntValue & 2) != 0;
    if (client == 0)
        strcopy(name, maxlength, showName ? "Console" : "ADMIN");
    else if (showName)
        GetPlainName(client, name, maxlength);
    else if (GetUserFlagBits(client) & (ADMFLAG_GENERIC | ADMFLAG_ROOT))
        strcopy(name, maxlength, "ADMIN");
    else
        strcopy(name, maxlength, "PLAYER");
}

void Connect() {
    Database.Connect(OnConnected, "gokz");
}

void OnConnected(Database db, const char[] error, any data) {
    if (db == null) {
        LogError("Can't connect to the database: %s", error);
        CreateTimer(RETRY_INTERVAL, Timer_Connect);
        return;
    }

    char driver[16];
    db.Driver.GetIdentifier(driver, sizeof(driver));
    if (!StrEqual(driver, "mysql"))
        SetFailState("The \"gokz\" database must be MariaDB, not %s.", driver);

    gH_DB = db;
    gH_DB.SetCharset("utf8mb4");
    Transaction txn = new Transaction();
    txn.AddQuery(gC_CreateTable);
    txn.AddQuery(gC_SelectStart);
    gH_DB.Execute(txn, OnSetUp, OnSetUpFailed);
}

void OnSetUp(Database db, any data, int numQueries, DBResultSet[] results,
             any[] queryData) {
    results[1].FetchRow();
    results[1].FetchString(0, gC_Sender, sizeof(gC_Sender));
    gI_LastID = results[1].FetchInt(1);
    Poll();
}

void OnSetUpFailed(Database db, any data, int numQueries, const char[] error,
                   int failIndex, any[] queryData) {
    LogError("Can't set up the database: %s", error);
    delete gH_DB;
    CreateTimer(RETRY_INTERVAL, Timer_Connect);
}

void Timer_Connect(Handle timer) {
    Connect();
}

bool IsReady() {
    return gC_Sender[0] != '\0';
}

void Poll() {
    char query[512];
    gH_DB.Format(query, sizeof(query), gC_SelectNew, gI_LastID, gC_Sender);
    gH_DB.Query(OnPolled, query);
}

void Timer_Poll(Handle timer) {
    Poll();
}

void OnPolled(Database db, DBResultSet results, const char[] error, any data) {
    if (results == null) {
        LogError("Can't check for messages: %s", error);
        CreateTimer(RETRY_INTERVAL, Timer_Poll);
        return;
    }

    char prefix[128];
    Message message;
    while (results.FetchRow()) {
        gI_LastID = results.FetchInt(0);
        results.FetchString(1, prefix, sizeof(prefix));
        message.type = results.FetchInt(2);
        results.FetchString(3, message.name, sizeof(message.name));
        results.FetchString(4, message.text, sizeof(message.text));
        results.FetchString(5, message.map, sizeof(message.map));
        message.course = results.FetchInt(6);
        message.mode = results.FetchInt(7);
        message.runTime = results.FetchInt(8);
        message.timeType = results.FetchInt(9);
        message.firstTime = results.FetchInt(10) != 0;
        message.pbDiff = results.FetchInt(11);
        message.rank = results.FetchInt(12);
        message.maxRank = results.FetchInt(13);
        message.rankOverall = results.FetchInt(14);
        message.recordType = results.FetchInt(15);
        message.jumpType = results.FetchInt(16);
        message.jumpTier = results.FetchInt(17);
        message.distance = results.FetchFloat(18);
        // A server with newer versions can send values we don't know.
        if (message.type < MESSAGE_COUNT && message.mode < MODE_COUNT &&
            message.timeType < TIMETYPE_COUNT &&
            message.recordType < RECORDTYPE_COUNT &&
            message.jumpType < JUMPTYPE_COUNT &&
            message.jumpTier < DISTANCETIER_COUNT)
            Show(prefix, message);
    }
    CreateTimer(POLL_INTERVAL, Timer_Poll);
}

/**
 * Sends a message to the other servers.
 *
 * @param message   Message to send.
 * @return          Whether the database is ready to take it.
 */
bool Send(const Message message) {
    if (!IsReady())
        return false;

    char prefix[128], query[2048];
    gCV_gokz_chat_prefix.GetString(prefix, sizeof(prefix));
    CProcessVariables(prefix, sizeof(prefix));
    gH_DB.Format(
        query, sizeof(query), gC_Insert, gC_Sender, prefix, message.type,
        message.name, message.text, message.map, message.course, message.mode,
        message.runTime, message.timeType, message.firstTime, message.pbDiff,
        message.rank, message.maxRank, message.rankOverall, message.recordType,
        message.jumpType, message.jumpTier, message.distance);
    gH_DB.Query(OnWritten, query);
    return true;
}

void OnWritten(Database db, DBResultSet results, const char[] error, any data) {
    if (results == null)
        LogError("Can't write to the database: %s", error);
}

/**
 * Shows a message to every player. GOKZ writes the lines for runs, records,
 * global top times and jumpstats and plays their sounds, as it does for its own
 * server.
 *
 * @param prefix    Sending server's chat prefix, with color codes.
 * @param message   Message to show.
 */
void Show(const char[] prefix, const Message message) {
    switch (message.type) {
    case Message_Time: {
        if (IsNativeAvailable("GOKZ_LR_BroadcastTime"))
            GOKZ_LR_BroadcastTime(
                prefix, message.name, message.map, message.course, message.mode,
                GOKZ_DB_TimeIntToFloat(message.runTime), message.timeType,
                message.firstTime, GOKZ_DB_TimeIntToFloat(message.pbDiff),
                message.rank, message.maxRank);
    }
    case Message_Record: {
        if (IsNativeAvailable("GOKZ_LR_BroadcastRecord"))
            GOKZ_LR_BroadcastRecord(prefix, message.name, message.map,
                                    message.course, message.mode,
                                    message.recordType);
    }
    case Message_Jumpstat: {
        if (IsNativeAvailable("GOKZ_JS_BroadcastJumpstat"))
            GOKZ_JS_BroadcastJumpstat(prefix, message.name, message.jumpType,
                                      message.distance, message.jumpTier);
    }
    case Message_TopTime: {
        if (IsNativeAvailable("GOKZ_GB_BroadcastTopTimeByName"))
            GOKZ_GB_BroadcastTopTimeByName(prefix, message.name, message.course,
                                           message.mode, message.timeType,
                                           message.rank, message.rankOverall);
    }
    default:
        Print(prefix, message);
    }
}

bool IsNativeAvailable(const char[] name) {
    return GetFeatureStatus(FeatureType_Native, name) ==
           FeatureStatus_Available;
}

/**
 * Prints chat, an admin's message, a map change, a join or a leave to every
 * player in their language, and to the server console.
 *
 * @param prefix    Sending server's chat prefix, with color codes.
 * @param message   Message to print.
 */
void Print(const char[] prefix, const Message message) {
    char line[2 * LINE_MAX], coloredName[MAX_NAME_LENGTH + 2];
    FormatEx(coloredName, sizeof(coloredName), "\x06%s\x08", message.name);
    for (int client = 0; client <= MaxClients; client++) {
        if (client != 0 && !IsClientInGame(client))
            continue;

        if (message.type == Message_Say)
            FormatEx(line, sizeof(line), "%s\x04%T: \x01%s", prefix, "Say all",
                     client, message.name, message.text);
        else if (message.type == Message_Map)
            FormatEx(line, sizeof(line), "%s\x01%s: %T", prefix, message.name,
                     "Changing map", client, message.map);
        else if (message.type == Message_Join)
            FormatEx(line, sizeof(line), "%s\x08%T", prefix, "Player Joined",
                     client, coloredName);
        else if (message.type == Message_Leave)
            FormatEx(line, sizeof(line), "%s\x08%T", prefix, "Player Left",
                     client, coloredName, message.text);
        else
            FormatEx(line, sizeof(line), "%s\x01%s", prefix, message.text);
        if (client != 0)
            PrintToChat(client, " \x01%s", line);

        Color_StripFromChatText(line, line, sizeof(line));
        if (client != 0)
            PrintToConsole(client, "%s", line);
        else
            PrintToServer("%s", line);
    }
}
