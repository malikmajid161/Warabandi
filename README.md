# Warabandi

Flask website with the original MySQL database, triggers, procedures and reports.

## Windows

1. Extract the ZIP into a permanent folder on 64-bit Windows 10/11. Do not run it inside the ZIP.
2. Double-click `run_windows.bat` once. It checks Python, MySQL Server 8.4 and Cloudflare Tunnel, and installs missing software using Windows App Installer (winget). Internet is required for this setup. Approve the MySQL administrator prompt. If winget is missing, install or update App Installer from Microsoft Store, then retry.
3. The first launch installs Python libraries and imports `db/warabandi.sql` into a separate local MySQL data folder. Your original SQL is unchanged.
4. The app runs in the background and opens http://localhost:8000. Windows starts it automatically when you sign in next time. You do not need to reopen the batch file. Keep the extracted folder in the same location.
5. Open the desktop shortcut **Warabandi Public Link** to get the current public URL. Share that URL with your teacher. Login: `faizan`, password: `1234@` (unless you changed APP_USERNAME / APP_PASSWORD).

Your laptop must stay on, awake and connected to the internet while someone uses the public link. Free Cloudflare quick-tunnel URLs change whenever the tunnel restarts. The URL is saved in `%LOCALAPPDATA%/Warabandi/public-link.txt`; startup errors are in `app.log` and tunnel errors in `tunnel.log` in the same folder. A public link does not expose the MySQL port.

Data and the session key are stored under `%LOCALAPPDATA%/Warabandi`, outside this project. To disable auto-start, press Win+R, open `shell:startup`, and remove **Warabandi**. Restart Windows to stop the running background app. Setup only registers startup on the PC where you run the batch file.

If you already have a MySQL server, set DB_HOST, DB_PORT, DB_USER, DB_PASSWORD and DB_NAME in your terminal before running the batch file. The user must have permission to create the original tables, triggers, stored procedures and views. Import the SQL only into a dedicated project database.

This PC is configured to use the same `warabandi` database that Workbench opens on port 3306. Its private connection settings are stored in `%LOCALAPPDATA%/Warabandi/database.json`, outside the ZIP and Git repository. Explicit DB_* environment variables override those settings. On another PC without this settings file, the launcher uses its separate local demo database on port 3386. For a classroom demonstration, add a farmer on the website and run `SELECT id, registration_no, full_name FROM warabandi.farmer ORDER BY id DESC;` in Workbench. Rerun the query after each website change; an existing result grid does not update automatically. The test record `WEB-DEMO-001` / `Website Demo Farmer` was added through the website API and verified in Workbench.

## Files

- app.py: Flask routes, MySQL queries, authentication and local startup.
- db/warabandi.sql: original database schema, rules, sample data and reports.
- web/index.html: website interface.
- Warabandi_Project.docx: project document.
- run_windows.bat: one-time software setup, launcher and Windows auto-start registration.
- requirements.txt: required Python libraries.

## Vercel

Vercel runs the Flask application, but does not host the MySQL server. Import the original SQL into a compatible external MySQL 8 database before using the deployed website. Set DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, DB_NAME, DB_SSL=1, SECRET_KEY, APP_USERNAME and APP_PASSWORD in Vercel. SECRET_KEY must be a long random value. Use a separate strong login password for the public website.

Local public-tunnel login defaults to username `faizan` and password `1234@`; override APP_USERNAME and APP_PASSWORD before exposing it. Direct localhost access opens the website without login. Vercel requires login.
