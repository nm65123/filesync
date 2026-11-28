#!/bin/bash
# filesync, pasul 34: fara INSERT ... ON CONFLICT (PostgreSQL < 9.5): scrierile in index si
# crearea utilizatorilor in doi pasi (UPDATE, apoi INSERT daca nu era nimic).
# Ruleaza pe serverul filesync, in ~/filesync:  bash filesync-pas34.sh
cd ~/filesync || exit 1
source ~/.cargo/env 2>/dev/null
cat > src/admin.rs <<'FILESYNC_EOF'
use crate::index;
use crate::share;
use crate::util::{hash_password, human, parse_size, random_hex, valid_name};
use sqlx::PgPool;
use std::path::Path;

type Res<T> = Result<T, Box<dyn std::error::Error>>;

pub const HELP: &str = "\
filesync                          porneste serverul
filesync adduser <nume>           creeaza un utilizator (cere parola)
filesync passwd <nume>            schimba parola
filesync users                    listeaza utilizatorii
filesync quota <nume> <marime>    cota: 10G, 500M, 1T sau none (nelimitat)
filesync email <nume> <adresa>    adresa de e-mail (none = fara)
filesync group <nume> <grup>      grupul (none = fara)
filesync admin <nume> on|off      drept de administrator
filesync disable <nume>           dezactiveaza contul
filesync enable <nume>            reactiveaza contul
filesync addtoken <nume>          creeaza un token (parola de aplicatie)
filesync tokens <nume>            listeaza tokenurile
filesync deltoken <nume> <id|all> sterge un token sau pe toate
filesync reindex [nume]           reface indexul dupa ce este pe disc
filesync share <nume> <cale> [--days N] [--password]
                                  creeaza un link public catre un fisier sau director
filesync shares [nume]            listeaza linkurile
filesync unshare <cod>            sterge un link
filesync gencert <nume|ip>... [--force]
                                  genereaza un certificat self-signed
filesync help                     acest text";

fn arg<'a>(args: &'a [String], index: usize, what: &str) -> Res<&'a str> {
    args.get(index)
        .map(String::as_str)
        .ok_or_else(|| format!("lipseste: {what}").into())
}

fn none_or(value: &str) -> Option<&str> {
    (!matches!(value, "none" | "-" | "")).then_some(value)
}

/// Comenzi care nu au nevoie de baza de date. Intoarce true daca a rulat una.
pub fn local(data: &Path, args: &[String]) -> Res<bool> {
    match args.first().map(String::as_str) {
        Some("help" | "--help" | "-h") => println!("{HELP}"),
        Some("gencert") => gencert(data, &args[1..])?,
        _ => return Ok(false),
    }
    Ok(true)
}

/// Comenzi de administrare. Intoarce true daca a rulat una, false daca trebuie pornit serverul.
pub async fn run(pool: &PgPool, data: &Path, args: &[String]) -> Res<bool> {
    let Some(command) = args.first().map(String::as_str) else {
        return Ok(false);
    };
    match command {
        "adduser" => {
            let name = arg(args, 1, "numele")?;
            if !valid_name(name) {
                return Err("nume invalid: doar litere mici, cifre, punct, - si _".into());
            }
            let hash = read_password(name)?;
            let done = sqlx::query(
                // (fara ON CONFLICT, ca sa mearga si pe PostgreSQL mai vechi de 9.5)
                "INSERT INTO users (name, password) SELECT $1, $2 WHERE NOT EXISTS (SELECT 1 FROM users WHERE name = $1)",
            )
            .bind(name)
            .bind(&hash)
            .execute(pool)
            .await?;
            if done.rows_affected() == 0 {
                return Err(format!("utilizatorul {name} exista deja (foloseste passwd)").into());
            }
            eprintln!("utilizator creat: {name}");
        }
        "passwd" => {
            let name = arg(args, 1, "numele")?;
            let hash = read_password(name)?;
            let done = sqlx::query("UPDATE users SET password = $2 WHERE name = $1")
                .bind(name)
                .bind(&hash)
                .execute(pool)
                .await?;
            changed(done.rows_affected(), name)?;
        }
        "users" => list_users(pool).await?,
        "share" => {
            let name = arg(args, 1, "numele")?;
            let path = arg(args, 2, "calea fisierului sau a directorului")?;
            let mut days = None;
            let mut password = None;
            let mut rest = args[3..].iter();
            while let Some(option) = rest.next() {
                match option.as_str() {
                    "--days" => {
                        let value = rest.next().ok_or("--days are nevoie de un numar")?;
                        days = Some(value.parse::<i64>().map_err(|_| "--days are nevoie de un numar")?);
                    }
                    "--password" => {
                        eprint!("parola pentru link: ");
                        let mut line = String::new();
                        std::io::stdin().read_line(&mut line)?;
                        let line = line.trim_end_matches(['\r', '\n']).to_string();
                        if line.is_empty() {
                            return Err("parola nu poate fi goala".into());
                        }
                        password = Some(line);
                    }
                    other => return Err(format!("optiune necunoscuta: {other}").into()),
                }
            }
            let (id,) = sqlx::query_as::<_, (i32,)>("SELECT id FROM users WHERE name = $1")
                .bind(name)
                .fetch_optional(pool)
                .await?
                .ok_or_else(|| format!("utilizator inexistent: {name}"))?;
            let (token, path, expires) =
                share::new_share(pool, data, id, name, path, password.as_deref(), days)
                    .await
                    .map_err(|(_, message)| message)?;
            eprintln!(
                "link creat pentru {name}:{path}{}{}",
                if password.is_some() { ", cu parola" } else { "" },
                match (days, expires) {
                    (Some(days), Some(_)) => format!(", expira in {days} zile"),
                    _ => ", fara expirare".to_string(),
                }
            );
            println!("{}", link(&token));
        }
        "shares" => {
            let only = args.get(1).map(String::as_str);
            let rows = sqlx::query_as::<_, (String, String, String, Option<String>, bool, i64)>(
                "SELECT s.token, u.name, s.path, to_char(s.expires, 'YYYY-MM-DD HH24:MI'),
                        s.password IS NOT NULL, s.downloads
                 FROM shares s JOIN users u ON u.id = s.owner
                 WHERE $1::text IS NULL OR u.name = $1
                 ORDER BY u.name, s.created",
            )
            .bind(only)
            .fetch_all(pool)
            .await?;
            println!(
                "{:<32} {:<16} {:<17} {:<6} {:>9}  {}",
                "COD", "UTILIZATOR", "EXPIRA", "PAROLA", "DESCARCAT", "CALE"
            );
            for (token, name, path, expires, password, downloads) in rows {
                println!(
                    "{:<32} {:<16} {:<17} {:<6} {:>9}  {}",
                    token,
                    name,
                    expires.as_deref().unwrap_or("niciodata"),
                    if password { "da" } else { "nu" },
                    downloads,
                    path
                );
            }
        }
        "unshare" => {
            let token = arg(args, 1, "codul linkului")?;
            let done = sqlx::query("DELETE FROM shares WHERE token = $1")
                .bind(token)
                .execute(pool)
                .await?;
            if done.rows_affected() == 0 {
                return Err(format!("link inexistent: {token}").into());
            }
            eprintln!("link sters");
        }
        "reindex" => {
            let only = args.get(1).map(String::as_str);
            let users = sqlx::query_as::<_, (i32, String)>("SELECT id, name FROM users ORDER BY name")
                .fetch_all(pool)
                .await?;
            if let Some(name) = only {
                if !users.iter().any(|(_, n)| n == name) {
                    return Err(format!("utilizator inexistent: {name}").into());
                }
            }
            for (id, name) in users.into_iter().filter(|(_, n)| only.is_none_or(|o| o == n)) {
                let root = data.join("files").join(&name);
                let stats = index::sync(pool, &root, id, "").await.map_err(|e| e.to_string())?;
                println!(
                    "{name}: {} noi, {} modificate, {} disparute",
                    stats.added, stats.updated, stats.removed
                );
            }
        }
        "quota" => {
            let name = arg(args, 1, "numele")?;
            let quota = parse_size(arg(args, 2, "marimea (ex. 10G sau none)")?)
                .ok_or("marime invalida: foloseste 10G, 500M, 1T sau none")?;
            let done = sqlx::query("UPDATE users SET quota = $2 WHERE name = $1")
                .bind(name)
                .bind(quota)
                .execute(pool)
                .await?;
            changed(done.rows_affected(), name)?;
        }
        "email" => {
            let name = arg(args, 1, "numele")?;
            let email = none_or(arg(args, 2, "adresa")?);
            let done = sqlx::query("UPDATE users SET email = $2 WHERE name = $1")
                .bind(name)
                .bind(email)
                .execute(pool)
                .await?;
            changed(done.rows_affected(), name)?;
        }
        "group" => {
            let name = arg(args, 1, "numele")?;
            let group = none_or(arg(args, 2, "grupul")?);
            let done = sqlx::query("UPDATE users SET grp = $2 WHERE name = $1")
                .bind(name)
                .bind(group)
                .execute(pool)
                .await?;
            changed(done.rows_affected(), name)?;
        }
        "admin" => {
            let name = arg(args, 1, "numele")?;
            let on = match arg(args, 2, "on sau off")? {
                "on" => true,
                "off" => false,
                _ => return Err("foloseste on sau off".into()),
            };
            let done = sqlx::query("UPDATE users SET admin = $2 WHERE name = $1")
                .bind(name)
                .bind(on)
                .execute(pool)
                .await?;
            changed(done.rows_affected(), name)?;
        }
        "disable" | "enable" => {
            let name = arg(args, 1, "numele")?;
            let done = sqlx::query("UPDATE users SET active = $2 WHERE name = $1")
                .bind(name)
                .bind(command == "enable")
                .execute(pool)
                .await?;
            changed(done.rows_affected(), name)?;
        }
        "addtoken" => {
            let name = arg(args, 1, "numele")?;
            let token = random_hex()?;
            let hash = blake3::hash(token.as_bytes()).to_hex().to_string();
            let done = sqlx::query(
                "INSERT INTO tokens (hash, user_id) SELECT $1, id FROM users WHERE name = $2",
            )
            .bind(&hash)
            .bind(name)
            .execute(pool)
            .await?;
            if done.rows_affected() == 0 {
                return Err(format!("utilizator inexistent: {name}").into());
            }
            eprintln!("token creat, id {}", &hash[..8]);
            println!("{token}");
        }
        "tokens" => {
            let name = arg(args, 1, "numele")?;
            let rows = sqlx::query_as::<_, (String, String)>(
                "SELECT left(t.hash, 8), to_char(t.created, 'YYYY-MM-DD HH24:MI')
                 FROM tokens t JOIN users u ON u.id = t.user_id
                 WHERE u.name = $1 ORDER BY t.created",
            )
            .bind(name)
            .fetch_all(pool)
            .await?;
            for (id, created) in &rows {
                println!("{id}  {created}");
            }
            eprintln!("{} token(uri) pentru {name}", rows.len());
        }
        "deltoken" => {
            let name = arg(args, 1, "numele")?;
            let id = arg(args, 2, "id-ul tokenului sau all")?;
            let prefix = if id == "all" { "" } else { id };
            let done = sqlx::query(
                "DELETE FROM tokens
                 WHERE user_id = (SELECT id FROM users WHERE name = $1)
                   AND left(hash, length($2)) = $2",
            )
            .bind(name)
            .bind(prefix)
            .execute(pool)
            .await?;
            eprintln!("{} token(uri) sterse", done.rows_affected());
        }
        other => return Err(format!("comanda necunoscuta: {other}\n\n{HELP}").into()),
    }
    Ok(true)
}

fn changed(rows: u64, name: &str) -> Res<()> {
    if rows == 0 {
        return Err(format!("utilizator inexistent: {name}").into());
    }
    eprintln!("salvat: {name}");
    Ok(())
}

fn read_password(name: &str) -> Res<String> {
    eprint!("parola pentru {name}: ");
    let mut password = String::new();
    std::io::stdin().read_line(&mut password)?;
    let password = password.trim_end_matches(['\r', '\n']);
    if password.len() < 8 {
        return Err("parola trebuie sa aiba cel putin 8 caractere".into());
    }
    Ok(hash_password(password)?)
}

/// Adresa completa a unui link, daca stim sub ce adresa este vazut serverul.
fn link(token: &str) -> String {
    let base = std::env::var("FILESYNC_URL")
        .ok()
        .map(|url| url.trim_end_matches('/').to_string())
        .filter(|url| !url.is_empty())
        .or_else(|| {
            let listen: std::net::SocketAddr = std::env::var("FILESYNC_LISTEN").ok()?.parse().ok()?;
            (!listen.ip().is_unspecified()).then(|| format!("https://{listen}"))
        });
    match base {
        Some(base) => format!("{base}/s/{token}"),
        None => {
            eprintln!("(seteaza FILESYNC_URL ca sa primesti adresa completa)");
            format!("/s/{token}")
        }
    }
}

async fn list_users(pool: &PgPool) -> Res<()> {
    let rows = sqlx::query_as::<_, (String, Option<String>, Option<String>, Option<i64>, bool, bool, i64, i64)>(
        "SELECT u.name, u.email, u.grp, u.quota, u.admin, u.active,
                (SELECT count(*) FROM tokens t WHERE t.user_id = u.id),
                (SELECT COALESCE(SUM(f.size), 0)::bigint FROM files f
                 WHERE f.owner = u.id AND NOT f.deleted)
         FROM users u ORDER BY u.name",
    )
    .fetch_all(pool)
    .await?;
    println!(
        "{:<20} {:<28} {:<12} {:>10} {:>10} {:<5} {:<6} {}",
        "NUME", "EMAIL", "GRUP", "FOLOSIT", "COTA", "ADMIN", "ACTIV", "TOKENURI"
    );
    for (name, email, group, quota, admin, active, tokens, used) in rows {
        println!(
            "{:<20} {:<28} {:<12} {:>10} {:>10} {:<5} {:<6} {}",
            name,
            email.as_deref().unwrap_or("-"),
            group.as_deref().unwrap_or("-"),
            human(used as u64),
            quota.map(|q| human(q as u64)).unwrap_or_else(|| "nelimitat".into()),
            if admin { "da" } else { "nu" },
            if active { "da" } else { "nu" },
            tokens
        );
    }
    Ok(())
}

/// Certificate pentru HTTPS fara autoritate publica, facute cu `openssl`:
/// o autoritate proprie (CA), pe care calculatoarele o instaleaza o singura data,
/// si certificatul serverului, semnat de ea. Rularea din nou pastreaza autoritatea,
/// deci calculatoarele nu trebuie sa reinstaleze nimic.
fn gencert(data: &Path, args: &[String]) -> Res<()> {
    let force = args.iter().any(|a| a == "--force");
    let names: Vec<&String> = args.iter().filter(|a| *a != "--force").collect();
    if names.is_empty() {
        return Err("gencert: da cel putin un nume sau o adresa IP".into());
    }
    let dir = data.join("tls");
    std::fs::create_dir_all(&dir)?;
    let (ca, ca_key) = (dir.join("ca.pem"), dir.join("ca-key.pem"));
    let (cert, key) = (dir.join("cert.pem"), dir.join("key.pem"));
    let have_ca = ca.exists() && ca_key.exists();

    if cert.exists() && !have_ca && !force {
        return Err(format!(
            "exista un certificat de tip vechi: {}\n\
             Cel nou il inlocuieste, iar calculatoarele care l-au instalat vor trebui sa \
             instaleze o data certificatul nou. Daca asta vrei, adauga --force.",
            cert.display()
        )
        .into());
    }

    let openssl = |arguments: &[&std::ffi::OsStr]| -> Res<()> {
        let status = std::process::Command::new("openssl")
            .args(arguments)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .map_err(|e| format!("nu pot rula openssl (este instalat?): {e}"))?;
        if !status.success() {
            return Err("openssl a esuat".into());
        }
        Ok(())
    };
    let os = std::ffi::OsStr::new;
    let ec = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes"].map(os);

    // 1. Autoritatea, doar daca nu exista (sau la --force).
    if !have_ca || force {
        let mut arguments = vec![os("req"), os("-x509")];
        arguments.extend(ec);
        let subject = format!("/CN=filesync CA {}", names[0]);
        arguments.extend([
            os("-days"), os("3650"),
            os("-subj"), os(&subject),
            os("-addext"), os("basicConstraints=critical,CA:TRUE,pathlen:0"),
            os("-addext"), os("keyUsage=critical,keyCertSign,cRLSign"),
            os("-keyout"), ca_key.as_os_str(),
            os("-out"), ca.as_os_str(),
        ]);
        openssl(&arguments)?;
    }

    // 2. Certificatul serverului, semnat de autoritate.
    let san = names
        .iter()
        .map(|n| match n.parse::<std::net::IpAddr>() {
            Ok(_) => format!("IP:{n}"),
            Err(_) => format!("DNS:{n}"),
        })
        .collect::<Vec<_>>()
        .join(",");
    let (request, extensions, signed) = (dir.join("server.csr"), dir.join("server.ext"), dir.join("server.pem"));
    std::fs::write(
        &extensions,
        format!(
            "subjectAltName={san}\nbasicConstraints=critical,CA:FALSE\n\
             keyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n"
        ),
    )?;
    let mut arguments = vec![os("req"), os("-new")];
    arguments.extend(ec);
    let subject = format!("/CN={}", names[0]);
    arguments.extend([os("-subj"), os(&subject), os("-keyout"), key.as_os_str(), os("-out"), request.as_os_str()]);
    openssl(&arguments)?;
    openssl(&[
        os("x509"), os("-req"), os("-in"), request.as_os_str(),
        os("-CA"), ca.as_os_str(), os("-CAkey"), ca_key.as_os_str(), os("-CAcreateserial"),
        os("-days"), os("825"), os("-extfile"), extensions.as_os_str(),
        os("-out"), signed.as_os_str(),
    ])?;
    // Serverul trimite certificatul lui urmat de cel al autoritatii.
    let mut chain = std::fs::read(&signed)?;
    chain.extend(std::fs::read(&ca)?);
    std::fs::write(&cert, chain)?;
    for leftover in [&request, &extensions, &signed, &dir.join("ca.srl")] {
        let _ = std::fs::remove_file(leftover);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for secret in [&key, &ca_key] {
            std::fs::set_permissions(secret, std::fs::Permissions::from_mode(0o600))?;
        }
    }

    println!("certificatul serverului: {} ({san}, 825 de zile)", cert.display());
    println!("certificatul de instalat pe calculatoare: {}", ca.display());
    println!("amprenta lui, de comparat la instalare:");
    let _ = std::process::Command::new("openssl")
        .args(["x509", "-noout", "-fingerprint", "-sha256", "-in"])
        .arg(&ca)
        .status();
    if have_ca && !force {
        println!("Autoritatea a ramas aceeasi: calculatoarele nu trebuie sa reinstaleze nimic.");
    }
    println!("Reporneste serverul ca sa foloseasca certificatul nou.");
    Ok(())
}
FILESYNC_EOF
cat > src/index.rs <<'FILESYNC_EOF'
//! Indexul de fisiere din PostgreSQL.
//!
//! Discul este sursa de adevar. Dupa fiecare scriere, indexul este adus la zi, iar fiecare
//! modificare primeste un numar de ordine (`seq`). Un client de sincronizare cere
//! "tot ce s-a schimbat dupa seq N". Stergerile raman in index ca randuri marcate `deleted`.

use serde::Serialize;
use sqlx::PgPool;
use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};

pub type Res<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

#[derive(Serialize)]
pub struct Entry {
    pub path: String,
    pub dir: bool,
    pub size: i64,
    pub hash: String,
    pub mtime: i64,
    pub version: i64,
    pub seq: i64,
    pub deleted: bool,
}

#[derive(Default, Debug)]
pub struct Stats {
    pub added: usize,
    pub updated: usize,
    pub removed: usize,
}

struct OnDisk {
    dir: bool,
    size: i64,
    mtime: i64,
}

/// Scrie sau innoieste un rand din index si intoarce versiunea noua. In doi pasi (UPDATE,
/// apoi INSERT daca nu era nimic), nu cu ON CONFLICT, ca sa mearga si pe PostgreSQL < 9.5;
/// este sigur fiindca scrierile unui utilizator se fac sub blocarea din `lock`.
async fn upsert(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    owner: i32,
    path: &str,
    is_dir: bool,
    size: i64,
    hash: &str,
    mtime: i64,
) -> Res<i64> {
    let updated = sqlx::query_as::<_, (i64,)>(
        "UPDATE files
         SET is_dir = $3, size = $4, hash = $5, modified = to_timestamp($6),
             version = version + 1, seq = nextval('files_seq'), deleted = false
         WHERE owner = $1 AND path = $2
         RETURNING version",
    )
    .bind(owner)
    .bind(path)
    .bind(is_dir)
    .bind(size)
    .bind(hash)
    .bind(mtime as f64)
    .fetch_optional(&mut **tx)
    .await?;
    if let Some((version,)) = updated {
        return Ok(version);
    }
    let (version,) = sqlx::query_as::<_, (i64,)>(
        "INSERT INTO files (owner, path, is_dir, size, hash, modified, seq)
         VALUES ($1, $2, $3, $4, $5, to_timestamp($6), nextval('files_seq'))
         RETURNING version",
    )
    .bind(owner)
    .bind(path)
    .bind(is_dir)
    .bind(size)
    .bind(hash)
    .bind(mtime as f64)
    .fetch_one(&mut **tx)
    .await?;
    Ok(version)
}

/// Directoarele parinte ale unei cai: "a/b/c.txt" -> ["a", "a/b"].
fn parents(path: &str) -> Vec<&str> {
    path.match_indices('/').map(|(i, _)| &path[..i]).collect()
}

fn mtime_of(meta: &std::fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Data fisierului de pe disc, in secunde.
pub fn disk_mtime(path: &Path) -> i64 {
    std::fs::metadata(path).map(|m| mtime_of(&m)).unwrap_or(0)
}

fn hash_file(path: &Path) -> std::io::Result<String> {
    let mut file = std::fs::File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buffer = vec![0u8; 1 << 20];
    loop {
        let n = file.read(&mut buffer)?;
        if n == 0 {
            break;
        }
        hasher.update(&buffer[..n]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

/// Tot ce exista pe disc la `rel` si sub el (fara legaturi simbolice).
fn walk(root: &Path, rel: &str, found: &mut HashMap<String, OnDisk>) {
    let full = if rel.is_empty() { root.to_path_buf() } else { root.join(rel) };
    let Ok(meta) = std::fs::symlink_metadata(&full) else {
        return;
    };
    if meta.is_file() {
        found.insert(
            rel.to_string(),
            OnDisk { dir: false, size: meta.len() as i64, mtime: mtime_of(&meta) },
        );
    } else if meta.is_dir() {
        if !rel.is_empty() {
            found.insert(rel.to_string(), OnDisk { dir: true, size: 0, mtime: 0 });
        }
        let Ok(entries) = std::fs::read_dir(&full) else {
            return;
        };
        for entry in entries.flatten() {
            let Some(name) = entry.file_name().to_str().map(str::to_string) else {
                eprintln!("ignorat (nume care nu este UTF-8): {:?}", entry.path());
                continue;
            };
            if name.starts_with(".filesync-part-") {
                continue; // transfer in curs
            }
            let child = if rel.is_empty() { name } else { format!("{rel}/{name}") };
            walk(root, &child, found);
        }
    }
}

pub type Tx = sqlx::Transaction<'static, sqlx::Postgres>;

/// Incepe o scriere in indexul unui utilizator. Cat timp tranzactia este deschisa,
/// nimeni altcineva nu scrie in indexul lui.
pub async fn begin(pool: &PgPool, owner: i32) -> Res<Tx> {
    let mut tx = pool.begin().await?;
    lock(&mut tx, owner).await?;
    Ok(tx)
}

/// Versiunea curenta a unei cai; None daca nu exista (sau a fost stearsa).
pub async fn live_version(tx: &mut Tx, owner: i32, path: &str) -> Res<Option<i64>> {
    let row = sqlx::query_as::<_, (i64,)>(
        "SELECT version FROM files WHERE owner = $1 AND path = $2 AND NOT deleted",
    )
    .bind(owner)
    .bind(path)
    .fetch_optional(&mut **tx)
    .await?;
    Ok(row.map(|(version,)| version))
}

/// Inregistreaza un fisier scris prin API (hash-ul este deja cunoscut). Intoarce versiunea.
pub async fn record_file(
    tx: &mut Tx,
    owner: i32,
    path: &str,
    size: i64,
    hash: &str,
    mtime: i64,
) -> Res<i64> {
    for dir in parents(path) {
        ensure_dir(tx, owner, dir).await?;
    }
    upsert(tx, owner, path, false, size, hash, mtime).await
}

/// Scrierile in index ale unui utilizator se fac pe rand, ca ordinea `seq` sa fie
/// aceeasi cu ordinea in care devin vizibile.
async fn lock(tx: &mut sqlx::Transaction<'_, sqlx::Postgres>, owner: i32) -> Res<()> {
    sqlx::query("SELECT pg_advisory_xact_lock($1)")
        .bind(owner as i64)
        .execute(&mut **tx)
        .await?;
    Ok(())
}

async fn ensure_dir(tx: &mut sqlx::Transaction<'_, sqlx::Postgres>, owner: i32, path: &str) -> Res<()> {
    // Randul exista si este un director viu: nimic de facut. Altfel il innoim sau il cream.
    let updated = sqlx::query(
        "UPDATE files
         SET is_dir = true, size = 0, hash = '', deleted = false,
             version = version + 1, seq = nextval('files_seq')
         WHERE owner = $1 AND path = $2 AND (deleted OR NOT is_dir)",
    )
    .bind(owner)
    .bind(path)
    .execute(&mut **tx)
    .await?;
    if updated.rows_affected() == 0 {
        sqlx::query(
            "INSERT INTO files (owner, path, is_dir, size, hash, seq)
             SELECT $1, $2, true, 0, '', nextval('files_seq')
             WHERE NOT EXISTS (SELECT 1 FROM files WHERE owner = $1 AND path = $2)",
        )
        .bind(owner)
        .bind(path)
        .execute(&mut **tx)
        .await?;
    }
    Ok(())
}

/// Aduce indexul la zi cu discul pentru `rel` si tot ce este sub el
/// (`rel` gol inseamna tot spatiul utilizatorului). `root` este directorul utilizatorului.
pub async fn sync(pool: &PgPool, root: &Path, owner: i32, rel: &str) -> Res<Stats> {
    let (walk_root, walk_rel) = (root.to_path_buf(), rel.to_string());
    let disk = tokio::task::spawn_blocking(move || {
        let mut found = HashMap::new();
        walk(&walk_root, &walk_rel, &mut found);
        found
    })
    .await?;

    let rows = sqlx::query_as::<_, (String, bool, i64, i64)>(
        "SELECT path, is_dir, size, extract(epoch from modified)::bigint
         FROM files
         WHERE owner = $1 AND NOT deleted
           AND ($2 = '' OR path = $2 OR left(path, length($2) + 1) = $2 || '/')",
    )
    .bind(owner)
    .bind(rel)
    .fetch_all(pool)
    .await?;
    let known: HashMap<String, (bool, i64, i64)> =
        rows.into_iter().map(|(p, d, s, m)| (p, (d, s, m))).collect();

    // Ce s-a schimbat: nou, modificat (alta marime sau alta data), disparut.
    let mut stats = Stats::default();
    let mut changed: Vec<String> = Vec::new();
    for (path, on_disk) in &disk {
        match known.get(path) {
            Some((dir, size, mtime))
                if *dir == on_disk.dir
                    && (on_disk.dir || (*size == on_disk.size && *mtime == on_disk.mtime)) => {}
            Some(_) => {
                stats.updated += 1;
                changed.push(path.clone());
            }
            None => {
                stats.added += 1;
                changed.push(path.clone());
            }
        }
    }
    changed.sort(); // directoarele inaintea continutului lor
    let gone: Vec<String> = known.keys().filter(|p| !disk.contains_key(*p)).cloned().collect();
    stats.removed = gone.len();

    // Hash-ul se calculeaza doar pentru fisierele noi sau modificate.
    let mut hashes: HashMap<String, String> = HashMap::new();
    for path in &changed {
        if !disk[path].dir {
            let full: PathBuf = root.join(path);
            match tokio::task::spawn_blocking(move || hash_file(&full)).await? {
                Ok(hash) => {
                    hashes.insert(path.clone(), hash);
                }
                Err(e) => eprintln!("nu pot citi {path}: {e}"),
            }
        }
    }

    if changed.is_empty() && gone.is_empty() {
        return Ok(stats);
    }
    let mut tx = pool.begin().await?;
    lock(&mut tx, owner).await?;
    for path in &changed {
        let on_disk = &disk[path];
        let hash = match (on_disk.dir, hashes.get(path)) {
            (true, _) => "",
            (false, Some(hash)) => hash.as_str(),
            (false, None) => continue, // fisierul a disparut intre timp
        };
        for dir in parents(path) {
            if !known.contains_key(dir) && !disk.contains_key(dir) {
                ensure_dir(&mut tx, owner, dir).await?;
            }
        }
        upsert(&mut tx, owner, path, on_disk.dir, on_disk.size, hash, on_disk.mtime).await?;
    }
    if !gone.is_empty() {
        sqlx::query(
            "UPDATE files
             SET deleted = true, size = 0, version = version + 1, seq = nextval('files_seq')
             WHERE owner = $1 AND NOT deleted AND path = ANY($2)",
        )
        .bind(owner)
        .bind(&gone)
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    Ok(stats)
}

/// Dupa o mutare pe disc, copiaza randurile din index de la `src` la `dst`, cu tot cu hash,
/// ca fisierele mutate sa nu mai fie citite din nou. `sync` face apoi restul.
pub async fn carry(pool: &PgPool, owner: i32, src: &str, dst: &str) -> Res<()> {
    let mut tx = pool.begin().await?;
    lock(&mut tx, owner).await?;
    // Intai randurile de la destinatie care exista deja, apoi cele noi (fara ON CONFLICT).
    sqlx::query(
        "UPDATE files AS d
         SET is_dir = s.is_dir, size = s.size, hash = s.hash, modified = s.modified,
             version = d.version + 1, seq = nextval('files_seq'), deleted = false
         FROM files AS s
         WHERE s.owner = $1 AND NOT s.deleted
           AND (s.path = $2 OR left(s.path, length($2) + 1) = $2 || '/')
           AND d.owner = $1 AND d.path = $3 || substr(s.path, length($2) + 1)",
    )
    .bind(owner)
    .bind(src)
    .bind(dst)
    .execute(&mut *tx)
    .await?;
    sqlx::query(
        "INSERT INTO files (owner, path, is_dir, size, hash, modified, seq)
         SELECT s.owner, $3 || substr(s.path, length($2) + 1), s.is_dir, s.size, s.hash, s.modified,
                nextval('files_seq')
         FROM files AS s
         WHERE s.owner = $1 AND NOT s.deleted
           AND (s.path = $2 OR left(s.path, length($2) + 1) = $2 || '/')
           AND NOT EXISTS (SELECT 1 FROM files AS d
                           WHERE d.owner = $1 AND d.path = $3 || substr(s.path, length($2) + 1))",
    )
    .bind(owner)
    .bind(src)
    .bind(dst)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(())
}

/// Spatiul folosit de un utilizator, din index.
pub async fn used(pool: &PgPool, owner: i32) -> Res<i64> {
    let (total,) = sqlx::query_as::<_, (i64,)>(
        "SELECT COALESCE(SUM(size), 0)::bigint FROM files WHERE owner = $1 AND NOT deleted",
    )
    .bind(owner)
    .fetch_one(pool)
    .await?;
    Ok(total)
}

/// Modificarile de dupa `since`, in ordine. Intoarce si daca mai sunt altele dupa `limit`.
pub async fn changes(pool: &PgPool, owner: i32, since: i64, limit: i64) -> Res<(Vec<Entry>, bool)> {
    let rows = sqlx::query_as::<_, (String, bool, i64, String, i64, i64, i64, bool)>(
        "SELECT path, is_dir, size, hash, extract(epoch from modified)::bigint,
                version, seq, deleted
         FROM files WHERE owner = $1 AND seq > $2 ORDER BY seq LIMIT $3",
    )
    .bind(owner)
    .bind(since)
    .bind(limit + 1)
    .fetch_all(pool)
    .await?;
    let more = rows.len() as i64 > limit;
    let entries = rows
        .into_iter()
        .take(limit as usize)
        .map(|(path, dir, size, hash, mtime, version, seq, deleted)| Entry {
            path,
            dir,
            size,
            hash,
            mtime,
            version,
            seq,
            deleted,
        })
        .collect();
    Ok((entries, more))
}
FILESYNC_EOF
echo "Scris. Urmeaza:"
echo "  cd ~/filesync && cargo build --release && install -m 755 target/release/filesync /usr/local/bin/filesync && systemctl restart filesync && git add -A && git commit -m 'Server: fara ON CONFLICT (PostgreSQL 9.4)' && git push"
