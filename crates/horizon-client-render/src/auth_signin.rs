//! Signing in with a Microsoft account from inside the game (the launcher's
//! device-code flow, `launcher/src/account.rs`, in the client: for launches
//! with no launcher handing over a session file, like the handheld ports).
//! The secrets it returns stay with the caller: the game keeps the access
//! token in memory (`auth::AuthSession`) and the refresh token in its own
//! saved-account file. Nothing here is logged.
use serde_json::{Value, json};
use std::{
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const SCOPE: &str = "XboxLive.signin offline_access";

/// The launcher's Azure app registration, configured the same way it is
/// there: `HORIZON_MSA_CLIENT_ID` in the environment, or at compile time.
pub fn client_id() -> Option<String> {
    std::env::var("HORIZON_MSA_CLIENT_ID")
        .ok()
        .filter(|v| !v.is_empty())
        .or_else(|| option_env!("HORIZON_MSA_CLIENT_ID").map(str::to_owned))
}

/// The services the flow talks to (overridable in debug builds for tests).
#[derive(Clone)]
pub struct Endpoints {
    pub microsoft: String,
    pub xbox_user: String,
    pub xsts: String,
    pub minecraft: String,
}

impl Endpoints {
    pub fn live() -> Self {
        let microsoft = std::env::var("HORIZON_MSA_MICROSOFT_ENDPOINT")
            .ok()
            .filter(|_| cfg!(debug_assertions))
            .unwrap_or_else(|| "https://login.microsoftonline.com/consumers/oauth2/v2.0".into());
        Self {
            microsoft,
            xbox_user: "https://user.auth.xboxlive.com/user/authenticate".into(),
            xsts: "https://xsts.auth.xboxlive.com/xsts/authorize".into(),
            minecraft: "https://api.minecraftservices.com".into(),
        }
    }
}

/// A signed-in account: the profile plus both tokens. The refresh token is
/// the caller's to keep (only ever in the saved-account file); the access
/// token goes into the in-memory session and nowhere else.
pub struct SignedIn {
    pub name: String,
    /// The profile UUID without dashes.
    pub uuid: String,
    pub xuid: Option<String>,
    pub access_token: String,
    pub refresh_token: String,
}

impl SignedIn {
    pub fn session(&self) -> crate::auth::AuthSession {
        let mut session = crate::auth::AuthSession::new(
            &self.name,
            crate::auth::parse_uuid(&self.uuid).unwrap_or(0),
            &self.access_token,
        );
        session.xuid = self.xuid.clone();
        session
    }
}

/// The saved-account file's name, beside `options.txt` in the player folder.
pub const SAVED_FILE: &str = "horizon-account.json";

/// The account kept between runs so the next start renews it without the
/// browser dance: its profile and its refresh token. The token is only ever
/// in this file (owner-only, like the launcher's stores); never logged.
pub struct SavedAccount {
    pub name: String,
    /// The profile UUID without dashes.
    pub uuid: String,
    pub xuid: Option<String>,
    pub refresh_token: String,
}

impl std::fmt::Debug for SavedAccount {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SavedAccount")
            .field("name", &self.name)
            .field("uuid", &self.uuid)
            .field("refresh_token", &"<hidden>")
            .finish()
    }
}

impl SavedAccount {
    pub fn from_signed_in(signed: &SignedIn) -> Self {
        Self {
            name: signed.name.clone(),
            uuid: signed.uuid.clone(),
            xuid: signed.xuid.clone(),
            refresh_token: signed.refresh_token.clone(),
        }
    }

    /// The account kept in `dir`, if there is a usable one.
    pub fn load(dir: &Path) -> Option<Self> {
        let v: Value =
            serde_json::from_str(&std::fs::read_to_string(dir.join(SAVED_FILE)).ok()?).ok()?;
        let field = |k: &str| v.get(k).and_then(Value::as_str).filter(|s| !s.is_empty());
        let uuid = crate::auth::parse_uuid(field("uuid")?)?;
        Some(Self {
            name: field("name")?.to_owned(),
            uuid: format!("{uuid:032x}"),
            xuid: v.get("xuid").and_then(Value::as_str).map(str::to_owned),
            refresh_token: field("refresh_token")?.to_owned(),
        })
    }

    /// Keep this account in `dir` for the next start's renewal.
    pub fn save(&self, dir: &Path) -> std::io::Result<()> {
        let text = json!({
            "name": self.name,
            "uuid": self.uuid,
            "xuid": self.xuid,
            "refresh_token": self.refresh_token,
        })
        .to_string();
        let path = dir.join(SAVED_FILE);
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&path)?;
            file.write_all(text.as_bytes())
        }
        #[cfg(not(unix))]
        {
            std::fs::write(&path, text)
        }
    }

    /// Forget the kept account (signing out).
    pub fn delete(dir: &Path) {
        let _ = std::fs::remove_file(dir.join(SAVED_FILE));
    }
}

/// Progress the sign-in screen shows while [`sign_in`] blocks on its thread.
#[derive(Clone, Debug)]
pub enum Update {
    /// Show this code at this address (the player approves it in a browser).
    Code { uri: String, user_code: String },
    /// A step's label while the tokens are traded in.
    Progress(&'static str),
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

fn str_field(v: &Value, key: &str) -> Option<String> {
    v.get(key).and_then(Value::as_str).map(str::to_owned)
}

/// One request's result: the status and the JSON body (empty when there is
/// none). Transport errors name the service, never the URL.
fn send(
    method: &str,
    url: &str,
    body: Option<Value>,
    form: Option<Vec<(&str, &str)>>,
    bearer: Option<&str>,
    service: &str,
) -> Result<(u16, Value), String> {
    let mut request = crate::auth::agent().request(method, url);
    if let Some(token) = bearer {
        request = request.set("Authorization", &format!("Bearer {token}"));
    }
    let result = match (body, form) {
        (Some(value), _) => request
            .set("Content-Type", "application/json")
            .send_string(&value.to_string()),
        (None, Some(fields)) => request.send_form(&fields),
        (None, None) => request.call(),
    };
    let response = match result {
        Ok(r) => r,
        Err(ureq::Error::Status(_, r)) => r,
        Err(ureq::Error::Transport(_)) => {
            return Err(format!(
                "Could not reach {service}. Check the connection and try again."
            ));
        }
    };
    let status = response.status();
    let text = response.into_string().unwrap_or_default();
    let value = serde_json::from_str(&text).unwrap_or_else(|_| Value::Object(Default::default()));
    Ok((status, value))
}

fn post_json(url: &str, body: Value, service: &str) -> Result<(u16, Value), String> {
    send("POST", url, Some(body), None, None, service)
}

fn get_bearer(url: &str, token: &str, service: &str) -> Result<(u16, Value), String> {
    send("GET", url, None, None, Some(token), service)
}

/// What the player types at the verification page.
pub struct DeviceCode {
    pub user_code: String,
    pub verification_uri: String,
    interval: u64,
    expires_at: u64,
    device_code: String,
}

fn parse_device_code(status: u16, v: &Value) -> Result<DeviceCode, String> {
    match (
        status,
        str_field(v, "user_code"),
        str_field(v, "device_code"),
    ) {
        (200, Some(user_code), Some(device_code)) => Ok(DeviceCode {
            user_code,
            verification_uri: str_field(v, "verification_uri")
                .unwrap_or_else(|| "https://www.microsoft.com/link".into()),
            interval: v
                .get("interval")
                .and_then(Value::as_u64)
                .unwrap_or(5)
                .clamp(1, 60),
            expires_at: now().saturating_add(
                v.get("expires_in")
                    .and_then(Value::as_u64)
                    .unwrap_or(900)
                    .min(3600),
            ),
            device_code,
        }),
        _ => Err(oauth_error(v)),
    }
}

fn device_code(ep: &Endpoints, client_id: &str) -> Result<DeviceCode, String> {
    let (status, v) = send(
        "POST",
        &format!("{}/devicecode", ep.microsoft),
        None,
        Some(vec![("client_id", client_id), ("scope", SCOPE)]),
        None,
        "Microsoft",
    )?;
    parse_device_code(status, &v)
}

/// The OAuth error codes as messages for the player.
fn oauth_error(v: &Value) -> String {
    match v.get("error").and_then(Value::as_str) {
        Some("authorization_declined") => "Sign-in was declined in the browser.".into(),
        Some("expired_token") => "The sign-in code expired. Start again.".into(),
        Some("bad_verification_code") => "The sign-in code was not recognised. Start again.".into(),
        Some("invalid_grant") => "Microsoft sign-in is no longer valid. Sign in again.".into(),
        Some("invalid_client" | "unauthorized_client") => {
            "Microsoft refused this app registration (client ID).".into()
        }
        Some(_) | None => "Microsoft sign-in failed.".into(),
    }
}

/// The Microsoft tokens; the access token only lasts for the Xbox step.
struct MsTokens {
    access: String,
    refresh: String,
}

fn ms_tokens(status: u16, v: &Value) -> Result<MsTokens, String> {
    match (
        status,
        str_field(v, "access_token"),
        str_field(v, "refresh_token"),
    ) {
        (200, Some(access), Some(refresh)) => Ok(MsTokens { access, refresh }),
        _ => Err(oauth_error(v)),
    }
}

enum Poll {
    Pending,
    SlowDown,
    Unreachable(String),
    Busy,
    Done(MsTokens),
}

fn poll(ep: &Endpoints, client_id: &str, code: &DeviceCode) -> Result<Poll, String> {
    let sent = send(
        "POST",
        &format!("{}/token", ep.microsoft),
        None,
        Some(vec![
            ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
            ("client_id", client_id),
            ("device_code", &code.device_code),
        ]),
        None,
        "Microsoft",
    );
    let (status, v) = match sent {
        Ok(answer) => answer,
        Err(unreachable) => return Ok(Poll::Unreachable(unreachable)),
    };
    match v.get("error").and_then(Value::as_str) {
        Some("authorization_pending") => return Ok(Poll::Pending),
        Some("slow_down") => return Ok(Poll::SlowDown),
        _ if status == 429 || status >= 500 => return Ok(Poll::Busy),
        _ => {}
    }
    ms_tokens(status, &v).map(Poll::Done)
}

/// Wait for the player to finish in the browser, polling as asked, until the
/// code expires or `cancelled` says stop.
fn wait_for_sign_in(
    ep: &Endpoints,
    client_id: &str,
    code: &DeviceCode,
    cancelled: &dyn Fn() -> bool,
) -> Result<MsTokens, String> {
    let mut base = code.interval;
    let mut interval = base;
    let mut failed = None;
    loop {
        let until = std::time::Instant::now() + Duration::from_secs(interval);
        while std::time::Instant::now() < until {
            if cancelled() {
                return Err("Sign-in cancelled.".into());
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        if now() > code.expires_at {
            return Err(failed.unwrap_or_else(|| "The sign-in code expired. Start again.".into()));
        }
        match poll(ep, client_id, code)? {
            Poll::Pending => {
                failed = None;
                interval = base;
            }
            Poll::SlowDown => {
                failed = None;
                base = (base + 5).min(60);
                interval = base;
            }
            Poll::Unreachable(why) => {
                failed = Some(why);
                interval = (interval * 2).min(60);
            }
            Poll::Busy => {
                failed = None;
                interval = (interval * 2).min(60);
            }
            Poll::Done(tokens) => return Ok(tokens),
        }
    }
}

fn refresh_ms(ep: &Endpoints, client_id: &str, refresh: &str) -> Result<MsTokens, String> {
    let (status, v) = send(
        "POST",
        &format!("{}/token", ep.microsoft),
        None,
        Some(vec![
            ("grant_type", "refresh_token"),
            ("client_id", client_id),
            ("refresh_token", refresh),
            ("scope", SCOPE),
        ]),
        None,
        "Microsoft",
    )?;
    ms_tokens(status, &v)
}

/// The XSTS `XErr` codes, as the official launcher explains them.
fn xsts_error(code: u64) -> String {
    match code {
        2148916233 => format!(
            "This Microsoft account has no Xbox profile yet (error {code}). Sign in once at xbox.com to create one, then try again."
        ),
        2148916235 => {
            format!("Xbox Live is not available in your country or region (error {code}).")
        }
        2148916236 | 2148916237 => format!(
            "This account needs adult verification on xbox.com before it can play (error {code})."
        ),
        2148916238 => format!(
            "This is a child account (error {code}): an adult needs to add this account to a Microsoft family in Microsoft family settings."
        ),
        _ => format!("Xbox Live refused the sign-in (error {code})."),
    }
}

/// The Minecraft access token from the Microsoft one, through Xbox Live and XSTS.
struct Minecraft {
    token: String,
    xuid: Option<String>,
}

fn minecraft_login(
    ep: &Endpoints,
    ms_access: &str,
    update: &dyn Fn(Update),
) -> Result<Minecraft, String> {
    update(Update::Progress("Signing in to Xbox Live…"));
    let (status, xbl) = post_json(
        &ep.xbox_user,
        json!({
            "Properties": {
                "AuthMethod": "RPS",
                "SiteName": "user.auth.xboxlive.com",
                "RpsTicket": format!("d={ms_access}"),
            },
            "RelyingParty": "http://auth.xboxlive.com",
            "TokenType": "JWT",
        }),
        "Xbox Live",
    )?;
    let xbl_token = str_field(&xbl, "Token")
        .filter(|_| status == 200)
        .ok_or("Xbox Live refused the sign-in.")?;
    let (status, xsts) = post_json(
        &ep.xsts,
        json!({
            "Properties": { "SandboxId": "RETAIL", "UserTokens": [xbl_token] },
            "RelyingParty": "rp://api.minecraftservices.com/",
            "TokenType": "JWT",
        }),
        "Xbox Live",
    )?;
    if let Some(code) = xsts.get("XErr").and_then(Value::as_u64) {
        return Err(xsts_error(code));
    }
    let claims = xsts.pointer("/DisplayClaims/xui/0");
    let (Some(xsts_token), Some(uhs)) = (
        str_field(&xsts, "Token").filter(|_| status == 200),
        claims.and_then(|c| str_field(c, "uhs")),
    ) else {
        return Err("Xbox Live refused the sign-in.".into());
    };
    let xuid = claims.and_then(|c| str_field(c, "xid"));
    update(Update::Progress("Getting Minecraft session…"));
    let token = minecraft_token(ep, &format!("XBL3.0 x={uhs};{xsts_token}"))?;
    Ok(Minecraft { token, xuid })
}

/// The Minecraft access token from the XSTS one (`XBL3.0 x=<uhs>;<token>`):
/// `launcher/login` first, `login_with_xbox` as the fallback (as in the launcher).
fn minecraft_token(ep: &Endpoints, xtoken: &str) -> Result<String, String> {
    let launcher = post_json(
        &format!("{}/launcher/login", ep.minecraft),
        json!({ "xtoken": xtoken, "platform": "PC_LAUNCHER" }),
        "the Minecraft services",
    );
    if let Ok((200, v)) = &launcher
        && let Some(token) = str_field(v, "access_token")
    {
        return Ok(token);
    }
    let (status, mc) = post_json(
        &format!("{}/authentication/login_with_xbox", ep.minecraft),
        json!({ "identityToken": xtoken }),
        "the Minecraft services",
    )?;
    match (status, str_field(&mc, "access_token")) {
        (200, Some(token)) => Ok(token),
        (403, _) => {
            Err("The Minecraft services refused this app: it is not approved by Mojang yet.".into())
        }
        (429, _) => Err("Too many sign-ins in a short time. Wait a minute and try again.".into()),
        _ => Err("The Minecraft services refused the sign-in.".into()),
    }
}

/// The profile's (undashed UUID, name); the error says why not.
fn parse_profile(status: u16, v: &Value) -> Result<Option<(String, String)>, String> {
    match status {
        401 => Err("Microsoft sign-in is no longer valid. Sign in again.".into()),
        404 => Ok(None),
        200 => match (str_field(v, "id"), str_field(v, "name")) {
            (Some(uuid), Some(name)) => Ok(Some((uuid.replace('-', "").to_lowercase(), name))),
            _ => Err("Could not read the Minecraft profile.".into()),
        },
        _ => Err("Could not read the Minecraft profile.".into()),
    }
}

fn owns_minecraft(ep: &Endpoints, token: &str) -> Result<bool, String> {
    let (status, v) = get_bearer(
        &format!("{}/entitlements/mcstore", ep.minecraft),
        token,
        "the Minecraft services",
    )?;
    if status == 401 {
        return Err("Microsoft sign-in is no longer valid. Sign in again.".into());
    }
    if status != 200 {
        return Err("Could not check which games this account owns.".into());
    }
    Ok(v.get("items")
        .and_then(Value::as_array)
        .is_some_and(|items| {
            items.iter().any(|i| {
                matches!(
                    i.get("name").and_then(Value::as_str),
                    Some("game_minecraft" | "product_minecraft")
                )
            })
        }))
}

fn finish(ep: &Endpoints, tokens: MsTokens, update: &dyn Fn(Update)) -> Result<SignedIn, String> {
    let mc = minecraft_login(ep, &tokens.access, update)?;
    update(Update::Progress("Loading Minecraft profile…"));
    let (status, v) = get_bearer(
        &format!("{}/minecraft/profile", ep.minecraft),
        &mc.token,
        "the Minecraft services",
    )?;
    let Some((uuid, name)) = parse_profile(status, &v)? else {
        return Err(
            "This Microsoft account has no Minecraft profile yet. Buy Minecraft or claim it, then try again."
                .into(),
        );
    };
    if !owns_minecraft(ep, &mc.token)? {
        return Err("This Microsoft account does not own Minecraft: Java Edition.".into());
    }
    Ok(SignedIn {
        name,
        uuid,
        xuid: mc.xuid,
        access_token: mc.token,
        refresh_token: tokens.refresh,
    })
}

/// Sign in with the device-code flow, reporting the code and each step
/// through `update`. Blocks until the player approves (or `cancelled`):
/// run it on its own thread.
pub fn sign_in(
    client_id: &str,
    cancelled: &dyn Fn() -> bool,
    update: &dyn Fn(Update),
) -> Result<SignedIn, String> {
    let ep = Endpoints::live();
    let code = device_code(&ep, client_id)?;
    update(Update::Code {
        uri: code.verification_uri.clone(),
        user_code: code.user_code.clone(),
    });
    let tokens = wait_for_sign_in(&ep, client_id, &code, cancelled)?;
    finish(&ep, tokens, update)
}

/// Renew a signed-in account's session from its refresh token (startup, when
/// the game kept one): a fresh access token, or why not.
pub fn renew(client_id: &str, refresh_token: &str) -> Result<SignedIn, String> {
    let ep = Endpoints::live();
    let tokens = refresh_ms(&ep, client_id, refresh_token)?;
    finish(&ep, tokens, &|_| {})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ms_tokens_need_both_fields() {
        let ok = json!({"access_token": "a", "refresh_token": "r"});
        let tokens = ms_tokens(200, &ok).unwrap();
        assert_eq!(
            (tokens.access.as_str(), tokens.refresh.as_str()),
            ("a", "r")
        );
        assert!(ms_tokens(200, &json!({"access_token": "a"})).is_err());
        assert!(ms_tokens(401, &ok).is_err());
    }

    #[test]
    fn oauth_errors_read_as_player_messages() {
        assert_eq!(
            oauth_error(&json!({"error": "authorization_declined"})),
            "Sign-in was declined in the browser."
        );
        assert_eq!(
            oauth_error(&json!({"error": "invalid_client"})),
            "Microsoft refused this app registration (client ID)."
        );
        assert_eq!(oauth_error(&json!({})), "Microsoft sign-in failed.");
    }

    #[test]
    fn device_code_parses_and_bounds_the_wait() {
        let v = json!({
            "user_code": "ABCD-EFGH", "device_code": "dev-1",
            "verification_uri": "https://www.microsoft.com/link",
            "expires_in": 999999, "interval": 0,
        });
        let code = parse_device_code(200, &v).unwrap();
        assert_eq!(code.user_code, "ABCD-EFGH");
        assert_eq!(code.interval, 1);
        assert!(code.expires_at <= now() + 3600);
        assert!(parse_device_code(400, &v).is_err());
    }

    #[test]
    fn saved_account_round_trips_and_forgets() {
        let dir =
            std::env::temp_dir().join(format!("horizon-saved-account-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        assert!(SavedAccount::load(&dir).is_none());
        let account = SavedAccount {
            name: "Notch".into(),
            uuid: "069a79f444e94726a5befcA90e38aaf5".into(),
            xuid: Some("1234".into()),
            refresh_token: "tok".into(),
        };
        account.save(&dir).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.join(SAVED_FILE))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o077, 0, "the refresh token is owner-only");
        }
        let loaded = SavedAccount::load(&dir).unwrap();
        assert_eq!(loaded.name, "Notch");
        assert_eq!(loaded.uuid, account.uuid.to_lowercase());
        assert_eq!(loaded.xuid.as_deref(), Some("1234"));
        assert_eq!(loaded.refresh_token, "tok");
        SavedAccount::delete(&dir);
        assert!(SavedAccount::load(&dir).is_none());
        std::fs::write(dir.join(SAVED_FILE), "{not json").unwrap();
        assert!(SavedAccount::load(&dir).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn profile_parses_uuid_and_name() {
        let v = json!({"id": "069A79F4-44E9-4726-A5BE-FCA90E38Aaf5", "name": "Notch"});
        let (uuid, name) = parse_profile(200, &v).unwrap().unwrap();
        assert_eq!(uuid, "069a79f444e94726a5befcA90e38aaf5".to_lowercase());
        assert_eq!(name, "Notch");
        assert_eq!(parse_profile(404, &v).unwrap(), None);
        assert!(parse_profile(401, &v).is_err());
    }
}
