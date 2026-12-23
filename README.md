# Warabandi

Flask website with the original MySQL database, triggers, procedures and reports.

## Windows

1. Install Python and MySQL Server 8.4 (default installation location).
2. Extract the ZIP completely, then double-click `run_windows.bat`.
3. Open http://localhost:8000. The first launch installs Python libraries and imports `db/warabandi.sql` into a separate local MySQL data folder.
4. Keep the terminal open while using the website. Your data and session key are stored under `%LOCALAPPDATA%/Warabandi`, outside this project.

If you already have a MySQL server, set DB_HOST, DB_PORT, DB_USER, DB_PASSWORD and DB_NAME in your terminal before running the batch file. The user must have permission to create the original tables, triggers, stored procedures and views. Import the SQL only into a dedicated project database.

## Files

- app.py: Flask routes, MySQL queries, authentication and local startup.
- db/warabandi.sql: original database schema, rules, sample data and reports.
- web/index.html: website interface.
- Warabandi_Project.docx: project document.
- run_windows.bat: Windows launcher.
- requirements.txt: required Python libraries.

## Vercel

Vercel runs the Flask application, but does not host the MySQL server. Import the original SQL into a compatible external MySQL 8 database before using the deployed website. Set DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, DB_NAME, DB_SSL=1, SECRET_KEY, APP_USERNAME and APP_PASSWORD in Vercel. SECRET_KEY must be a long random value. Use a separate strong login password for the public website.

Local public-tunnel login defaults to username `faizan` and password `1234@`; override APP_USERNAME and APP_PASSWORD before exposing it. Direct localhost access opens the website without login. Vercel requires login.
