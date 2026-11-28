#!/bin/bash
# filesync, pasul 33: schema bazei de date merge si pe PostgreSQL vechi (9.4): "IF NOT EXISTS"
# la coloane, secvente si indexuri este rescris in blocuri DO.
# Ruleaza pe serverul filesync, in ~/filesync:  bash filesync-pas33.sh
cd ~/filesync || exit 1
source ~/.cargo/env 2>/dev/null
cat > src/main.rs <<'FILESYNC_EOF'
mod admin;
mod http;
mod index;
mod share;
mod util;
mod web;

use dav_server::{fakels::FakeLs, DavHandler};
use sqlx::postgres::PgPoolOptions;
use std::net::SocketAddr;
use std::path::PathBuf;

/// `ADD COLUMN IF NOT EXISTS`, `CREATE SEQUENCE IF NOT EXISTS` si `CREATE INDEX IF NOT EXISTS`
/// au aparut in PostgreSQL 9.5/9.6; pe baze mai vechi le rescriem ca blocuri DO care verifica
/// intai (merg pe orice versiune).
fn portable(sql: &str) -> String {
    let words: Vec<&str> = sql.split_whitespace().collect();
    // ALTER TABLE t ADD COLUMN IF NOT EXISTS c tip...
    if words.len() > 8 && words[..3] == ["ALTER", "TABLE", words[2]] && words[3..8] == ["ADD", "COLUMN", "IF", "NOT", "EXISTS"] {
        let (table, column) = (words[2], words[8]);
        let rest = words[9..].join(" ");
        return format!(
            "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = '{table}' AND column_name = '{column}') \
             THEN ALTER TABLE {table} ADD COLUMN {column} {rest}; END IF; END $$"
        );
    }
    // CREATE SEQUENCE IF NOT EXISTS s
    if words.len() == 6 && words[..5] == ["CREATE", "SEQUENCE", "IF", "NOT", "EXISTS"] {
        let name = words[5];
        return format!(
            "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = '{name}') THEN CREATE SEQUENCE {name}; END IF; END $$"
        );
    }
    // CREATE INDEX IF NOT EXISTS i ON ...
    if words.len() > 6 && words[..5] == ["CREATE", "INDEX", "IF", "NOT", "EXISTS"] {
        let name = words[5];
        let rest = words[6..].join(" ");
        return format!(
            "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = '{name}') THEN CREATE INDEX {name} {rest}; END IF; END $$"
        );
    }
    sql.to_string()
}

const SCHEMA: [&str; 16] = [
    "CREATE TABLE IF NOT EXISTS users (
        id       SERIAL PRIMARY KEY,
        name     TEXT NOT NULL UNIQUE,
        password TEXT NOT NULL
    )",
    "ALTER TABLE users ADD COLUMN IF NOT EXISTS email TEXT",
    "ALTER TABLE users ADD COLUMN IF NOT EXISTS grp TEXT",
    // NULL inseamna cota nelimitata
    "ALTER TABLE users ADD COLUMN IF NOT EXISTS quota BIGINT",
    "ALTER TABLE users ADD COLUMN IF NOT EXISTS admin BOOLEAN NOT NULL DEFAULT false",
    "ALTER TABLE users ADD COLUMN IF NOT EXISTS active BOOLEAN NOT NULL DEFAULT true",
    "CREATE TABLE IF NOT EXISTS tokens (
        hash    TEXT PRIMARY KEY,
        user_id INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        created TIMESTAMPTZ NOT NULL DEFAULT now()
    )",
    "CREATE TABLE IF NOT EXISTS files (
        owner    INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        path     TEXT NOT NULL,
        size     BIGINT NOT NULL,
        hash     TEXT NOT NULL,
        version  BIGINT NOT NULL DEFAULT 1,
        modified TIMESTAMPTZ NOT NULL DEFAULT now(),
        PRIMARY KEY (owner, path)
    )",
    // Indexul: directoare, stergeri pastrate ca randuri, numar de ordine al modificarii
    "ALTER TABLE files ADD COLUMN IF NOT EXISTS is_dir BOOLEAN NOT NULL DEFAULT false",
    "ALTER TABLE files ADD COLUMN IF NOT EXISTS deleted BOOLEAN NOT NULL DEFAULT false",
    "ALTER TABLE files ADD COLUMN IF NOT EXISTS seq BIGINT NOT NULL DEFAULT 0",
    "CREATE SEQUENCE IF NOT EXISTS files_seq",
    "CREATE INDEX IF NOT EXISTS files_owner_seq ON files (owner, seq)",
    // Randurile dinaintea indexului primesc si ele un numar de ordine
    "UPDATE files SET seq = nextval('files_seq') WHERE seq = 0",
    // Sesiunile interfetei web
    "CREATE TABLE IF NOT EXISTS sessions (
        token   TEXT PRIMARY KEY,
        user_id INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        created TIMESTAMPTZ NOT NULL DEFAULT now(),
        expires TIMESTAMPTZ NOT NULL
    )",
    // Linkuri publice de partajare
    "CREATE TABLE IF NOT EXISTS shares (
        token     TEXT PRIMARY KEY,
        owner     INT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        path      TEXT NOT NULL,
        password  TEXT,
        expires   TIMESTAMPTZ,
        created   TIMESTAMPTZ NOT NULL DEFAULT now(),
        downloads BIGINT NOT NULL DEFAULT 0
    )",
];

#[tokio::main]
async fn main() {
    if let Err(e) = start().await {
        eprintln!("eroare: {e}");
        std::process::exit(1);
    }
}

async fn start() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let data = PathBuf::from(
        std::env::var("FILESYNC_DATA").unwrap_or_else(|_| "/var/lib/filesync".into()),
    );
    if admin::local(&data, &args)? {
        return Ok(());
    }

    let url = std::env::var("DATABASE_URL").map_err(|_| "lipseste variabila DATABASE_URL")?;
    let pool = PgPoolOptions::new().max_connections(5).connect(&url).await?;
    for sql in SCHEMA {
        // Textul este al nostru (SCHEMA), doar rescris; nu vine de la utilizator.
        sqlx::query(sqlx::AssertSqlSafe(portable(sql))).execute(&pool).await?;
    }
    if admin::run(&pool, &data, &args).await? {
        return Ok(());
    }

    tokio::fs::create_dir_all(data.join("files")).await?;
    let tmp = data.join("tmp");
    let _ = tokio::fs::remove_dir_all(&tmp).await; // resturi de la transferuri intrerupte
    tokio::fs::create_dir_all(&tmp).await?;
    // Resturi de transferuri intrerupte din directoarele utilizatorilor.
    if let Ok(mut users) = tokio::fs::read_dir(data.join("files")).await {
        while let Ok(Some(user)) = users.next_entry().await {
            if let Ok(mut entries) = tokio::fs::read_dir(user.path()).await {
                while let Ok(Some(entry)) = entries.next_entry().await {
                    if entry.file_name().to_string_lossy().starts_with(".filesync-part-") {
                        let _ = tokio::fs::remove_file(entry.path()).await;
                    }
                }
            }
        }
    }

    // TLS: din variabile, sau certificatul creat cu `filesync gencert`.
    let cert = std::env::var("FILESYNC_TLS_CERT")
        .map(PathBuf::from)
        .unwrap_or_else(|_| data.join("tls/cert.pem"));
    let key = std::env::var("FILESYNC_TLS_KEY")
        .map(PathBuf::from)
        .unwrap_or_else(|_| data.join("tls/key.pem"));
    let tls = cert.exists() && key.exists();

    let dav = DavHandler::builder()
        .locksystem(FakeLs::new())
        .strip_prefix("/dav")
        .build_handler();
    // Calculatoarele instaleaza certificatul autoritatii, daca exista una.
    let ca = data.join("tls/ca.pem");
    let offered = if ca.exists() { ca } else { cert.clone() };
    let app = http::router(http::App {
        pool,
        data,
        dav,
        cert: tls.then_some(offered),
        tls,
        public_url: std::env::var("FILESYNC_URL")
            .ok()
            .map(|url| url.trim_end_matches('/').to_string())
            .filter(|url| !url.is_empty()),
        access_log: std::env::var("FILESYNC_LOG").is_ok_and(|v| v.split(',').any(|p| p.trim() == "access")),
    });

    let addr: SocketAddr = std::env::var("FILESYNC_LISTEN")
        .unwrap_or_else(|_| "127.0.0.1:8090".into())
        .parse()
        .map_err(|_| "FILESYNC_LISTEN trebuie sa fie de forma 192.168.0.48:8443")?;

    if tls {
        let config = axum_server::tls_rustls::RustlsConfig::from_pem_file(&cert, &key).await?;
        println!("ascult pe https://{addr}");
        axum_server::bind_rustls(addr, config)
            .serve(app.into_make_service_with_connect_info::<SocketAddr>())
            .await?;
    } else {
        // Fara TLS parolele ar circula necriptat, deci acceptam doar adresa locala,
        // sau un proxy care face el HTTPS (FILESYNC_INSECURE_HTTP=1).
        let allowed = std::env::var("FILESYNC_INSECURE_HTTP").is_ok_and(|v| v == "1");
        if !addr.ip().is_loopback() && !allowed {
            return Err(format!(
                "nu exista certificat TLS, iar {addr} nu este o adresa locala. \
                 Ruleaza `filesync gencert <ip sau nume>` sau, daca in fata este un proxy \
                 care face HTTPS, seteaza FILESYNC_INSECURE_HTTP=1."
            )
            .into());
        }
        println!("ascult pe http://{addr} (fara TLS)");
        let listener = tokio::net::TcpListener::bind(addr).await?;
        axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>()).await?;
    }
    Ok(())
}
FILESYNC_EOF
echo "Scris. Urmeaza:"
echo "  cd ~/filesync && cargo build --release && install -m 755 target/release/filesync /usr/local/bin/filesync && systemctl restart filesync && git add -A && git commit -m 'Server: schema compatibila cu PostgreSQL 9.4' && git push"
