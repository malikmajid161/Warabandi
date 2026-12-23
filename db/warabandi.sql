-- =====================================================================
--  WARABANDI DATABASE  (MySQL 8.4)
-- =====================================================================
--  WHAT IS WARABANDI?
--    Warabandi is the rotational irrigation system used in Pakistan.
--    Every farmer on a watercourse gets a fixed "turn" (day + time) to
--    take canal water, in proportion to the land he owns. Farmers pay a
--    seasonal water charge called ABIANA (per acre), and anyone who runs
--    water outside his turn is fined.
--
--  WHAT THIS PROJECT DOES
--    1. Stores the physical hierarchy (tehsil -> village -> watercourse -> outlet).
--    2. Stores farmers, their land, and their weekly water turns.
--    3. Lets farmers swap turns, approved by a tehsil officer.
--    4. Logs actual water use and fines turn violations automatically.
--    5. Generates seasonal abiana bills, records payments, and reports
--       recovery, defaulters and water shortfall.
--
--  HOW THE DATA IS ORGANISED (read top to bottom)
--
--    tehsil                      (district sub-division; "taluka" in Sindh)
--      |-- staff                 (officers who approve swaps)
--      |-- village
--            |-- farmer          (people who hold land and get water)
--            |-- watercourse     (a small channel serving one village)
--                  |-- outlet    (a gate where water leaves the watercourse)
--
--    farmer + outlet  -> land_holding   (acres a farmer owns under an outlet)
--    outlet + farmer  -> turn_slot      (weekly time window to take water)
--    turn_slot        -> swap_request   (two farmers exchange turns)
--    turn_slot        -> water_log      (what actually happened in a given week)
--    water_log        -> violation      (automatic fine if water used out of turn)
--    abiana_rate      -> abiana_bill    (one bill per farmer per season)
--    abiana_bill      -> payment        (money received against a bill)
--    violation        -> abiana_bill    (fines are added to the next bill)
--
--  UNITS USED EVERYWHERE
--    * Land is measured in ACRES.
--    * Time of day is stored as MINUTES SINCE MIDNIGHT (360 = 6:00 AM, 540 = 9:00 AM).
--    * weekday_no: 1 = Monday ... 7 = Sunday.
--    * Money is in rupees (Rs). Fine = Rs 5 for every minute of excess water.
--    * A full week = 168 hours. A farmer is entitled to a share of those
--      168 hours in proportion to his acres on that outlet.
--
--  SAMPLE DATA LOADED BY THIS FILE
--    * 2 tehsils: Depalpur (Okara district, Punjab) and Daur (Shaheed
--      Benazirabad district, Sindh), 2 villages each (4 villages total).
--    * 4 watercourses, 8 outlets, 2 officers, 64 farmers (16 per village,
--      8 per outlet). Names are common Punjabi and Sindhi names and do
--      not refer to real individuals.
--    * Turns, one week of water logs, 3 swap requests, 2 seasonal bills
--      per farmer, and payments for most farmers.
--
--  HOW TO RUN
--    Open this file in MySQL Workbench and run the WHOLE script
--    (Ctrl+Shift+Enter). Each of the 12 reports at the bottom opens in
--    its own result tab.
-- =====================================================================


-- =====================================================================
--  01. SCHEMA  (tables, rules, procedures, views)
-- =====================================================================

-- WARNING: the next line DELETES the whole warabandi database (all tables,
-- triggers, procedures, views and data) every time this file is run.
-- Never run this file after real data has been entered.
DROP DATABASE IF EXISTS warabandi;
CREATE DATABASE warabandi CHARACTER SET utf8mb4;
USE warabandi;
SET SESSION default_storage_engine = InnoDB;
-- The triggers below refuse to run unless the session uses READ COMMITTED.
SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;

-- ---------------------------------------------------------------------
-- TEHSIL: top of the hierarchy. A district sub-division (called a
-- "taluka" in Sindh). Everything else hangs below it.
-- ---------------------------------------------------------------------
CREATE TABLE tehsil (
  id INT PRIMARY KEY AUTO_INCREMENT,
  name VARCHAR(100) NOT NULL UNIQUE
);

-- ---------------------------------------------------------------------
-- VILLAGE: belongs to one tehsil. The same village name cannot be
-- repeated inside one tehsil.
-- ---------------------------------------------------------------------
CREATE TABLE village (
  id INT PRIMARY KEY AUTO_INCREMENT,
  tehsil_id INT NOT NULL,
  name VARCHAR(100) NOT NULL,
  UNIQUE (tehsil_id, name),
  FOREIGN KEY (tehsil_id) REFERENCES tehsil(id)
);

-- ---------------------------------------------------------------------
-- WATERCOURSE: a small irrigation channel serving a village.
-- "code" is its official label and must be unique.
-- ---------------------------------------------------------------------
CREATE TABLE watercourse (
  id INT PRIMARY KEY AUTO_INCREMENT,
  village_id INT NOT NULL,
  code VARCHAR(30) NOT NULL UNIQUE,
  FOREIGN KEY (village_id) REFERENCES village(id)
);

-- ---------------------------------------------------------------------
-- OUTLET: a gate (moga) on a watercourse where farmers take water.
-- Each outlet has 168 hours of water a week to share between farmers.
-- ---------------------------------------------------------------------
CREATE TABLE outlet (
  id INT PRIMARY KEY AUTO_INCREMENT,
  watercourse_id INT NOT NULL,
  code VARCHAR(30) NOT NULL UNIQUE,
  FOREIGN KEY (watercourse_id) REFERENCES watercourse(id)
);

-- ---------------------------------------------------------------------
-- FARMER: a landholder who is entitled to water.
-- registration_no is his unique registration number.
-- ---------------------------------------------------------------------
CREATE TABLE farmer (
  id INT PRIMARY KEY AUTO_INCREMENT,
  village_id INT NOT NULL,
  registration_no VARCHAR(30) NOT NULL UNIQUE,
  full_name VARCHAR(100) NOT NULL,
  FOREIGN KEY (village_id) REFERENCES village(id)
);

-- ---------------------------------------------------------------------
-- STAFF: tehsil officers. Only an officer of the same tehsil may
-- approve a turn swap on that tehsil's watercourses.
-- ---------------------------------------------------------------------
CREATE TABLE staff (
  id INT PRIMARY KEY AUTO_INCREMENT,
  tehsil_id INT NOT NULL,
  full_name VARCHAR(100) NOT NULL,
  FOREIGN KEY (tehsil_id) REFERENCES tehsil(id)
);

-- ---------------------------------------------------------------------
-- LAND_HOLDING: how many acres a farmer owns under an outlet.
-- Acres decide both his water entitlement and his abiana bill.
-- One row per (farmer, outlet); acres must be above zero.
-- ---------------------------------------------------------------------
CREATE TABLE land_holding (
  farmer_id INT NOT NULL,
  outlet_id INT NOT NULL,
  acres DECIMAL(10,2) NOT NULL CHECK (acres > 0),
  PRIMARY KEY (farmer_id, outlet_id),
  FOREIGN KEY (farmer_id) REFERENCES farmer(id),
  FOREIGN KEY (outlet_id) REFERENCES outlet(id)
);

-- ---------------------------------------------------------------------
-- TURN_SLOT: the weekly water schedule (the "warabandi" itself).
-- One row = one farmer may take water from one outlet on one weekday
-- between start_minute and end_minute (minutes since midnight).
-- Example: weekday_no 1, start 360, end 540 = Monday 6:00 AM to 9:00 AM.
-- ---------------------------------------------------------------------
CREATE TABLE turn_slot (
  id INT PRIMARY KEY AUTO_INCREMENT,
  outlet_id INT NOT NULL,
  farmer_id INT NOT NULL,
  -- 1 = Monday ... 7 = Sunday
  weekday_no TINYINT NOT NULL CHECK (weekday_no BETWEEN 1 AND 7),
  -- Minutes since midnight; a day has 1440 minutes.
  start_minute SMALLINT NOT NULL CHECK (start_minute >= 0),
  end_minute SMALLINT NOT NULL CHECK (end_minute <= 1440),
  -- A turn must end after it starts.
  CHECK (end_minute > start_minute),
  INDEX (outlet_id, weekday_no, start_minute),
  FOREIGN KEY (outlet_id) REFERENCES outlet(id),
  FOREIGN KEY (farmer_id) REFERENCES farmer(id)
);

-- ---------------------------------------------------------------------
-- SWAP_REQUEST: two farmers ask to exchange their turns.
-- status: pending -> approved or rejected by an officer.
-- The CHECK rules guarantee that a pending request has no officer or
-- decision date, and a decided request always has both.
-- ---------------------------------------------------------------------
CREATE TABLE swap_request (
  id INT PRIMARY KEY AUTO_INCREMENT,
  -- The two turn slots to exchange, and the farmer who owns each.
  slot_a INT NOT NULL,
  slot_b INT NOT NULL,
  farmer_a INT NOT NULL,
  farmer_b INT NOT NULL,
  status ENUM('pending','approved','rejected') NOT NULL DEFAULT 'pending',
  requested_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  -- Filled in only when an officer decides.
  decided_at DATETIME,
  officer_id INT,
  CHECK (slot_a <> slot_b AND farmer_a <> farmer_b),
  CHECK ((status = 'pending' AND officer_id IS NULL AND decided_at IS NULL)
      OR (status <> 'pending' AND officer_id IS NOT NULL AND decided_at IS NOT NULL)),
  FOREIGN KEY (slot_a) REFERENCES turn_slot(id),
  FOREIGN KEY (slot_b) REFERENCES turn_slot(id),
  FOREIGN KEY (farmer_a) REFERENCES farmer(id),
  FOREIGN KEY (farmer_b) REFERENCES farmer(id),
  FOREIGN KEY (officer_id) REFERENCES staff(id)
);

-- ---------------------------------------------------------------------
-- WATER_LOG: what actually happened in a given week for a turn.
-- scheduled_* = the turn as planned; actual_* = when water really ran.
-- week_start must be a Monday (WEEKDAY = 0). One log per slot per week.
-- A trigger below turns excess usage into a VIOLATION automatically.
-- ---------------------------------------------------------------------
CREATE TABLE water_log (
  id INT PRIMARY KEY AUTO_INCREMENT,
  slot_id INT NOT NULL,
  week_start DATE NOT NULL CHECK (WEEKDAY(week_start) = 0),
  farmer_id INT NOT NULL,
  scheduled_start DATETIME NOT NULL,
  scheduled_end DATETIME NOT NULL,
  actual_start DATETIME NOT NULL,
  actual_end DATETIME NOT NULL,
  CHECK (actual_end > actual_start),
  UNIQUE (slot_id, week_start),
  FOREIGN KEY (slot_id) REFERENCES turn_slot(id),
  FOREIGN KEY (farmer_id) REFERENCES farmer(id)
);

-- ---------------------------------------------------------------------
-- ABIANA_RATE: the water charge per acre for one season of one year.
-- Pakistan has two cropping seasons: Kharif (summer) and Rabi (winter).
-- ---------------------------------------------------------------------
CREATE TABLE abiana_rate (
  id INT PRIMARY KEY AUTO_INCREMENT,
  season_year SMALLINT NOT NULL,
  season ENUM('Kharif','Rabi') NOT NULL,
  rate_per_acre DECIMAL(10,2) NOT NULL CHECK (rate_per_acre >= 0),
  UNIQUE (season_year, season)
);

-- ---------------------------------------------------------------------
-- ABIANA_BILL: one bill per farmer per season (UNIQUE farmer + rate,
-- so bills can never be duplicated).
--   base_amount    = acres x rate_per_acre
--   penalty_amount = total of violation fines added to this bill
--   total due      = base_amount + penalty_amount
-- ---------------------------------------------------------------------
CREATE TABLE abiana_bill (
  id INT PRIMARY KEY AUTO_INCREMENT,
  farmer_id INT NOT NULL,
  rate_id INT NOT NULL,
  billed_acres DECIMAL(14,2) NOT NULL CHECK (billed_acres > 0),
  base_amount DECIMAL(20,2) NOT NULL CHECK (base_amount >= 0),
  penalty_amount DECIMAL(20,2) NOT NULL DEFAULT 0 CHECK (penalty_amount >= 0),
  issued_on DATE NOT NULL,
  due_on DATE NOT NULL,
  CHECK (due_on >= issued_on),
  UNIQUE (farmer_id, rate_id),
  FOREIGN KEY (farmer_id) REFERENCES farmer(id),
  FOREIGN KEY (rate_id) REFERENCES abiana_rate(id)
);

-- ---------------------------------------------------------------------
-- VIOLATION: a fine for taking water outside the scheduled turn.
-- Created automatically by a trigger (never inserted by hand).
-- bill_id stays NULL until the fine is added to a bill.
-- ---------------------------------------------------------------------
CREATE TABLE violation (
  id INT PRIMARY KEY AUTO_INCREMENT,
  water_log_id INT NOT NULL UNIQUE,
  excess_minutes INT NOT NULL CHECK (excess_minutes > 0),
  penalty_amount DECIMAL(12,2) NOT NULL CHECK (penalty_amount > 0),
  bill_id INT,
  FOREIGN KEY (water_log_id) REFERENCES water_log(id),
  FOREIGN KEY (bill_id) REFERENCES abiana_bill(id)
);

-- ---------------------------------------------------------------------
-- PAYMENT: money received against a bill. A bill may be paid in parts.
-- receipt_no is unique. A trigger rejects overpayment.
-- ---------------------------------------------------------------------
CREATE TABLE payment (
  id INT PRIMARY KEY AUTO_INCREMENT,
  bill_id INT NOT NULL,
  receipt_no VARCHAR(40) NOT NULL UNIQUE,
  amount DECIMAL(20,2) NOT NULL CHECK (amount > 0),
  paid_on DATE NOT NULL,
  FOREIGN KEY (bill_id) REFERENCES abiana_bill(id)
);

-- =====================================================================
--  BUSINESS RULES ENFORCED INSIDE THE DATABASE (triggers)
--  DELIMITER $$ tells Workbench that ";" inside a trigger or procedure
--  does not end the statement; "$$" does.
-- =====================================================================
DELIMITER $$

-- RULE: when a new turn is added.
--   1. the session must use READ COMMITTED isolation;
--   2. the farmer must own land on the same watercourse as the outlet;
--   3. two turns on the same outlet may not overlap in time.
-- The FOR UPDATE lock on the outlet row stops two people from creating
-- overlapping turns at the same instant.
CREATE TRIGGER bi_turn_slot BEFORE INSERT ON turn_slot FOR EACH ROW
BEGIN
  DECLARE course_id INT;
  IF @@transaction_isolation <> 'READ-COMMITTED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Use READ COMMITTED to write turns';
  END IF;
  SELECT watercourse_id INTO course_id FROM outlet WHERE id = NEW.outlet_id FOR UPDATE;
  IF NOT EXISTS (
    SELECT 1 FROM land_holding h JOIN outlet o ON o.id = h.outlet_id
    WHERE h.farmer_id = NEW.farmer_id AND o.watercourse_id = course_id
  ) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Farmer needs land on this watercourse';
  END IF;
  IF EXISTS (
    SELECT 1 FROM turn_slot
    WHERE outlet_id = NEW.outlet_id AND weekday_no = NEW.weekday_no
      AND start_minute < NEW.end_minute AND end_minute > NEW.start_minute
  ) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Overlapping turn on outlet';
  END IF;
END$$

-- RULE: when a turn is changed (for example a swap changes its farmer).
-- Same checks as above, plus the turn's ID and outlet can never change.
CREATE TRIGGER bu_turn_slot BEFORE UPDATE ON turn_slot FOR EACH ROW
BEGIN
  DECLARE course_id INT;
  IF @@transaction_isolation <> 'READ-COMMITTED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Use READ COMMITTED to write turns';
  END IF;
  IF NEW.id <> OLD.id OR NEW.outlet_id <> OLD.outlet_id THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Turn ID and outlet are fixed';
  END IF;
  SELECT watercourse_id INTO course_id FROM outlet WHERE id = NEW.outlet_id FOR UPDATE;
  IF NOT EXISTS (
    SELECT 1 FROM land_holding h JOIN outlet o ON o.id = h.outlet_id
    WHERE h.farmer_id = NEW.farmer_id AND o.watercourse_id = course_id
  ) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Farmer needs land on this watercourse';
  END IF;
  IF EXISTS (
    SELECT 1 FROM turn_slot
    WHERE id <> OLD.id AND outlet_id = NEW.outlet_id AND weekday_no = NEW.weekday_no
      AND start_minute < NEW.end_minute AND end_minute > NEW.start_minute
  ) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Overlapping turn on outlet';
  END IF;
END$$

-- RULE: every water log is checked right after it is saved.
--   1. It must match the farmer and times of the scheduled turn.
--   2. EXCESS = minutes of water used OUTSIDE the scheduled window.
--      (Water used inside the window is fine; finishing early is not a violation.)
--   3. If excess > 0, a VIOLATION row is created automatically with a
--      fine of Rs 5.00 per excess minute.
CREATE TRIGGER ai_water_log AFTER INSERT ON water_log FOR EACH ROW
BEGIN
  DECLARE excess INT;
  DECLARE assigned_farmer INT;
  DECLARE scheduled_from DATETIME;
  DECLARE scheduled_to DATETIME;
  SELECT farmer_id,
    TIMESTAMPADD(MINUTE, (weekday_no - 1) * 1440 + start_minute, NEW.week_start),
    TIMESTAMPADD(MINUTE, (weekday_no - 1) * 1440 + end_minute, NEW.week_start)
    INTO assigned_farmer, scheduled_from, scheduled_to
    FROM turn_slot WHERE id = NEW.slot_id FOR SHARE;
  IF NEW.farmer_id <> assigned_farmer OR NEW.scheduled_start <> scheduled_from
      OR NEW.scheduled_end <> scheduled_to THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Water log must match the scheduled turn';
  END IF;
  SET excess = CEIL((TIMESTAMPDIFF(SECOND, NEW.actual_start, NEW.actual_end)
    - GREATEST(0, TIMESTAMPDIFF(SECOND,
        GREATEST(NEW.actual_start, scheduled_from), LEAST(NEW.actual_end, scheduled_to)))) / 60);
  IF excess > 0 THEN
    INSERT INTO violation (water_log_id, excess_minutes, penalty_amount)
    VALUES (NEW.id, excess, excess * 5.00);
  END IF;
END$$

-- RULE: when a payment is recorded.
--   1. The session must use READ COMMITTED.
--   2. The payment may not be more than what is still owed on the bill
--      (bill total minus earlier payments).
--   3. The payment date must be between the bill's issue date and today.
CREATE TRIGGER bi_payment BEFORE INSERT ON payment FOR EACH ROW
BEGIN
  DECLARE total DECIMAL(20,2);
  DECLARE collected DECIMAL(20,2);
  DECLARE issued DATE;
  SELECT base_amount + penalty_amount, issued_on INTO total, issued
    FROM abiana_bill WHERE id = NEW.bill_id FOR UPDATE;
  SELECT COALESCE(SUM(amount), 0) INTO collected FROM payment WHERE bill_id = NEW.bill_id;
  IF @@transaction_isolation <> 'READ-COMMITTED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Use READ COMMITTED to record payments';
  END IF;
  IF NEW.amount > total - collected THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment exceeds outstanding balance';
  END IF;
  IF NEW.paid_on < issued OR NEW.paid_on > CURRENT_DATE THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment date must be between issue date and today';
  END IF;
END$$

-- =====================================================================
--  STORED PROCEDURES (multi-step operations that must succeed or fail whole)
-- =====================================================================

-- PROCEDURE: sp_approve_swap(request_id, approving_officer)
-- Approves a pending swap request and exchanges the two farmers' turns.
-- It refuses if:
--   * the request does not exist or is not pending;
--   * the two turns are on different watercourses;
--   * a turn's owner changed since the request was made;
--   * the officer does not serve the tehsil of that watercourse.
-- All changes happen in one transaction: any error rolls everything back.
CREATE PROCEDURE sp_approve_swap(IN request_id INT, IN approving_officer INT)
BEGIN
  DECLARE a, b, expected_a, expected_b, current_a, current_b, outlet_a, outlet_b INT;
  DECLARE course_a, course_b, officer_tehsil, course_tehsil INT;
  DECLARE request_status VARCHAR(10);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;

  START TRANSACTION;
  SELECT slot_a, slot_b, farmer_a, farmer_b, status
    INTO a, b, expected_a, expected_b, request_status
    FROM swap_request WHERE id = request_id FOR UPDATE;
  IF request_status IS NULL OR request_status <> 'pending' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Swap request must exist and be pending';
  END IF;
  -- Lock both turns in ascending ID order.
  -- (Always locking in the same order prevents two swaps deadlocking each other.)
  SELECT id INTO current_a FROM turn_slot WHERE id = LEAST(a, b) FOR UPDATE;
  SELECT id INTO current_b FROM turn_slot WHERE id = GREATEST(a, b) FOR UPDATE;
  SELECT farmer_id, outlet_id INTO current_a, outlet_a FROM turn_slot WHERE id = a FOR UPDATE;
  SELECT farmer_id, outlet_id INTO current_b, outlet_b FROM turn_slot WHERE id = b FOR UPDATE;
  SELECT watercourse_id INTO course_a FROM outlet WHERE id = outlet_a FOR SHARE;
  SELECT watercourse_id INTO course_b FROM outlet WHERE id = outlet_b FOR SHARE;
  IF course_a <> course_b OR current_a <> expected_a OR current_b <> expected_b THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Turns must share a watercourse and match the request';
  END IF;
  SELECT tehsil_id INTO course_tehsil FROM watercourse w JOIN village v ON v.id = w.village_id
    WHERE w.id = course_a;
  SELECT tehsil_id INTO officer_tehsil FROM staff WHERE id = approving_officer;
  IF officer_tehsil IS NULL OR officer_tehsil <> course_tehsil THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Officer must serve the watercourse tehsil';
  END IF;
  -- The actual swap: each turn gets the other turn's farmer.
  UPDATE turn_slot SET farmer_id = CASE id WHEN a THEN current_b ELSE current_a END
    WHERE id IN (a, b);
  UPDATE swap_request SET status = 'approved', officer_id = approving_officer,
    decided_at = CURRENT_TIMESTAMP WHERE id = request_id;
  COMMIT;
END$$

-- PROCEDURE: sp_generate_bills(rate_id, issue_date, due_date)
-- Creates one abiana bill for every landholder for the chosen season:
--   bill = total acres x rate_per_acre
-- Then attaches all unbilled violation fines (up to the issue date) to the
-- farmer's new bill and adds them to penalty_amount.
-- Safe to run twice for the same season: farmers who already have a bill
-- for that rate are skipped. A named lock stops two people running it at
-- once, and bills must be generated in issue-date order.
CREATE PROCEDURE sp_generate_bills(IN target_rate INT, IN issue_date DATE, IN due_date DATE)
BEGIN
  DECLARE unit_rate DECIMAL(10,2);
  DECLARE generation_lock INT DEFAULT 0;
  DECLARE previous_max_bill INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    IF generation_lock = 1 THEN DO RELEASE_LOCK('warabandi.generate_bills'); END IF;
    RESIGNAL;
  END;

  IF issue_date IS NULL OR due_date IS NULL OR due_date < issue_date OR issue_date > CURRENT_DATE THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid bill dates';
  END IF;
  SELECT GET_LOCK('warabandi.generate_bills', 10) INTO generation_lock;
  IF COALESCE(generation_lock, 0) <> 1 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Bill generation is busy';
  END IF;
  START TRANSACTION;
  SELECT rate_per_acre INTO unit_rate FROM abiana_rate WHERE id = target_rate FOR SHARE;
  IF unit_rate IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seasonal rate does not exist';
  END IF;
  IF EXISTS (SELECT 1 FROM abiana_bill WHERE issued_on > issue_date) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Generate seasonal bills in issue-date order';
  END IF;

  SELECT COALESCE(MAX(id), 0) INTO previous_max_bill FROM abiana_bill;

  -- Step 1: one new bill per farmer who does not already have one for this rate.
  INSERT INTO abiana_bill (farmer_id, rate_id, billed_acres, base_amount, issued_on, due_on)
  SELECT h.farmer_id, target_rate, SUM(h.acres), SUM(h.acres) * unit_rate, issue_date, due_date
  FROM land_holding h
  WHERE NOT EXISTS (
    SELECT 1 FROM abiana_bill b WHERE b.farmer_id = h.farmer_id AND b.rate_id = target_rate
  )
  GROUP BY h.farmer_id;

  -- Step 2: link unbilled fines to the new bills.
  -- Freeze issued bills. Pending penalties belong to the next billing run.
  UPDATE violation v
    JOIN water_log l ON l.id = v.water_log_id
    JOIN abiana_bill b ON b.farmer_id = l.farmer_id AND b.rate_id = target_rate
  SET v.bill_id = b.id
  WHERE v.bill_id IS NULL AND l.actual_end < issue_date + INTERVAL 1 DAY
    AND b.id > previous_max_bill;

  -- Step 3: add up each bill's fines into penalty_amount.
  UPDATE abiana_bill b
  JOIN (SELECT bill_id, SUM(penalty_amount) AS total FROM violation GROUP BY bill_id) v
    ON v.bill_id = b.id
  SET b.penalty_amount = v.total
  WHERE b.rate_id = target_rate AND b.id > previous_max_bill;
  COMMIT;
  DO RELEASE_LOCK('warabandi.generate_bills');
END$$
DELIMITER ;

-- =====================================================================
--  VIEWS (saved queries used by the reports)
-- =====================================================================

-- VIEW: v_entitled_vs_allotted
-- Compares the water a farmer SHOULD get with what he is actually given.
--   entitled_hours  = 168 x (his acres / total acres on the outlet), summed over his outlets
--   allotted_hours  = total length of his turn slots in hours
--   shortfall_hours = entitled - allotted (positive = he is short of water)
CREATE VIEW v_entitled_vs_allotted AS
WITH holdings AS (
  SELECT farmer_id, outlet_id, acres,
    SUM(acres) OVER (PARTITION BY outlet_id) AS outlet_acres
  FROM land_holding
), entitlement AS (
  SELECT farmer_id, SUM(168 * acres / outlet_acres) AS hours
  FROM holdings GROUP BY farmer_id
), allotment AS (
  SELECT farmer_id, SUM(end_minute - start_minute) / 60 AS hours
  FROM turn_slot GROUP BY farmer_id
)
SELECT f.id AS farmer_id, f.full_name, ROUND(COALESCE(e.hours, 0), 2) AS entitled_hours,
  ROUND(COALESCE(a.hours, 0), 2) AS allotted_hours,
  ROUND(COALESCE(e.hours, 0) - COALESCE(a.hours, 0), 2) AS shortfall_hours
FROM farmer f LEFT JOIN entitlement e ON e.farmer_id = f.id
LEFT JOIN allotment a ON a.farmer_id = f.id;

-- VIEW: v_recovery_by_tehsil
-- For each tehsil: number of bills, amount billed, amount collected and
-- recovery percentage (collected / billed x 100).
CREATE VIEW v_recovery_by_tehsil AS
SELECT t.id AS tehsil_id, t.name AS tehsil, COUNT(b.id) AS bills,
  COALESCE(SUM(b.base_amount + b.penalty_amount), 0) AS billed,
  COALESCE(SUM(p.collected), 0) AS collected,
  ROUND(100 * COALESCE(SUM(p.collected), 0) /
    NULLIF(SUM(b.base_amount + b.penalty_amount), 0), 2) AS recovery_pct
FROM tehsil t LEFT JOIN village v ON v.tehsil_id = t.id
LEFT JOIN farmer f ON f.village_id = v.id
LEFT JOIN abiana_bill b ON b.farmer_id = f.id
LEFT JOIN (SELECT bill_id, SUM(amount) AS collected FROM payment GROUP BY bill_id) p ON p.bill_id = b.id
GROUP BY t.id, t.name;

-- VIEW: v_defaulters
-- Farmers with bills more than 90 days past the due date that are not
-- fully paid, with the number of such bills and the balance still owed.
CREATE VIEW v_defaulters AS
SELECT b.farmer_id, f.full_name, COUNT(*) AS overdue_bills,
  SUM(b.base_amount + b.penalty_amount - COALESCE(p.collected, 0)) AS overdue_balance,
  MIN(b.due_on) AS oldest_due_date
FROM abiana_bill b JOIN farmer f ON f.id = b.farmer_id
LEFT JOIN (SELECT bill_id, SUM(amount) AS collected FROM payment GROUP BY bill_id) p ON p.bill_id = b.id
WHERE b.due_on < CURRENT_DATE - INTERVAL 90 DAY
  AND b.base_amount + b.penalty_amount > COALESCE(p.collected, 0)
GROUP BY b.farmer_id, f.full_name;


-- =====================================================================
--  02. SAMPLE DATA
--  Real places, invented people: the tehsils and villages are real
--  places in Pakistan; the farmer and officer names are common names
--  and are not real individuals. Do not treat this data as official.
-- =====================================================================
USE warabandi;
SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;

-- TEHSILS: one in Punjab and one in Sindh (Sindh calls a tehsil a "taluka").
--   1 = Depalpur, district Okara, Punjab
--   2 = Daur,     district Shaheed Benazirabad (old name Nawabshah), Sindh
INSERT INTO tehsil (id, name) VALUES (1, 'Depalpur (Punjab)'), (2, 'Daur (Sindh)');

-- VILLAGES: two per tehsil.
--   Klair Mumhand and Attary lie in the Klair Kalan union council of Depalpur.
--   Bandhi is a town committee in Daur taluka; Daur is the taluka headquarters.
INSERT INTO village (id, tehsil_id, name) VALUES
  (1, 1, 'Klair Mumhand'), (2, 1, 'Attary'), (3, 2, 'Bandhi'), (4, 2, 'Daur');

-- WATERCOURSES: one per village. Code = tehsil initials + WC + number.
--   DPL = Depalpur, DAU = Daur.
INSERT INTO watercourse (id, village_id, code) VALUES
  (1, 1, 'DPL-WC-1'), (2, 2, 'DPL-WC-2'), (3, 3, 'DAU-WC-1'), (4, 4, 'DAU-WC-2');

-- OUTLETS: two gates on each watercourse (8 in total). Code = watercourse + outlet number.
INSERT INTO outlet (id, watercourse_id, code) VALUES
  (1, 1, 'DPL-WC1-O1'), (2, 1, 'DPL-WC1-O2'), (3, 2, 'DPL-WC2-O1'), (4, 2, 'DPL-WC2-O2'),
  (5, 3, 'DAU-WC1-O1'), (6, 3, 'DAU-WC1-O2'), (7, 4, 'DAU-WC2-O1'), (8, 4, 'DAU-WC2-O2');

-- OFFICERS: one per tehsil. Officer 1 may only approve swaps in Depalpur,
-- officer 2 only in Daur.
INSERT INTO staff (id, tehsil_id, full_name) VALUES
  (1, 1, 'Muhammad Tariq Mehmood'), (2, 2, 'Abdul Latif Memon');

-- FARMERS: 64 in total, 16 per village.
--   Farmers  1-16 -> Klair Mumhand      Farmers 17-32 -> Attary      (Punjab)
--   Farmers 33-48 -> Bandhi             Farmers 49-64 -> Daur        (Sindh)
-- Registration number format: REG-001 ... REG-064.
INSERT INTO farmer (id, village_id, registration_no, full_name) VALUES
  (1, 1, 'REG-001', 'Muhammad Aslam Wattoo'),
  (2, 1, 'REG-002', 'Ghulam Abbas Joiya'),
  (3, 1, 'REG-003', 'Abdul Rehman Kharal'),
  (4, 1, 'REG-004', 'Muhammad Ashraf Arain'),
  (5, 1, 'REG-005', 'Rana Muhammad Iqbal'),
  (6, 1, 'REG-006', 'Chaudhry Nazir Ahmad Bhatti'),
  (7, 1, 'REG-007', 'Muhammad Sharif Dogar'),
  (8, 1, 'REG-008', 'Haji Allah Ditta'),
  (9, 1, 'REG-009', 'Muhammad Yaqoob Gujjar'),
  (10, 1, 'REG-010', 'Zulfiqar Ali Khokhar'),
  (11, 1, 'REG-011', 'Muhammad Riaz Wattoo'),
  (12, 1, 'REG-012', 'Abdul Majeed Arain'),
  (13, 1, 'REG-013', 'Sardar Muhammad Hussain Kharal'),
  (14, 1, 'REG-014', 'Muhammad Anwar Joiya'),
  (15, 1, 'REG-015', 'Haji Ghulam Rasool Bhatti'),
  (16, 1, 'REG-016', 'Muhammad Bashir Rajput'),
  (17, 2, 'REG-017', 'Muhammad Nawaz Dogar'),
  (18, 2, 'REG-018', 'Ahmad Yar Wattoo'),
  (19, 2, 'REG-019', 'Muhammad Saleem Arain'),
  (20, 2, 'REG-020', 'Rana Abdul Ghaffar'),
  (21, 2, 'REG-021', 'Chaudhry Muhammad Shafi Gujjar'),
  (22, 2, 'REG-022', 'Muhammad Din Kharal'),
  (23, 2, 'REG-023', 'Haji Muhammad Ismail'),
  (24, 2, 'REG-024', 'Muhammad Latif Joiya'),
  (25, 2, 'REG-025', 'Ghulam Mustafa Bhatti'),
  (26, 2, 'REG-026', 'Muhammad Afzal Khokhar'),
  (27, 2, 'REG-027', 'Muhammad Tariq Rajput'),
  (28, 2, 'REG-028', 'Abdul Sattar Arain'),
  (29, 2, 'REG-029', 'Muhammad Munir Dogar'),
  (30, 2, 'REG-030', 'Malik Muhammad Hanif'),
  (31, 2, 'REG-031', 'Muhammad Khalid Wattoo'),
  (32, 2, 'REG-032', 'Rana Muhammad Arshad'),
  (33, 3, 'REG-033', 'Allah Bachayo Soomro'),
  (34, 3, 'REG-034', 'Muhammad Ibrahim Jokhio'),
  (35, 3, 'REG-035', 'Ali Nawaz Magsi'),
  (36, 3, 'REG-036', 'Abdul Ghani Rind'),
  (37, 3, 'REG-037', 'Ghulam Qadir Mahar'),
  (38, 3, 'REG-038', 'Muhammad Khan Jatoi'),
  (39, 3, 'REG-039', 'Haji Nabi Bakhsh Chandio'),
  (40, 3, 'REG-040', 'Ghulam Rasool Lashari'),
  (41, 3, 'REG-041', 'Muhammad Bux Abro'),
  (42, 3, 'REG-042', 'Khair Muhammad Kalhoro'),
  (43, 3, 'REG-043', 'Abdul Hameed Khoso'),
  (44, 3, 'REG-044', 'Shah Nawaz Mangrio'),
  (45, 3, 'REG-045', 'Muhammad Siddique Unar'),
  (46, 3, 'REG-046', 'Haji Dost Muhammad Palijo'),
  (47, 3, 'REG-047', 'Ghulam Nabi Dahar'),
  (48, 3, 'REG-048', 'Muhammad Hashim Shaikh'),
  (49, 4, 'REG-049', 'Wali Muhammad Soomro'),
  (50, 4, 'REG-050', 'Abdul Waheed Jokhio'),
  (51, 4, 'REG-051', 'Muhammad Yousuf Magsi'),
  (52, 4, 'REG-052', 'Pir Bux Rind'),
  (53, 4, 'REG-053', 'Ghulam Shabbir Mahar'),
  (54, 4, 'REG-054', 'Muhammad Ismail Chandio'),
  (55, 4, 'REG-055', 'Fazal Muhammad Lashari'),
  (56, 4, 'REG-056', 'Allah Dino Abro'),
  (57, 4, 'REG-057', 'Muhammad Saleh Kalhoro'),
  (58, 4, 'REG-058', 'Nazar Muhammad Khoso'),
  (59, 4, 'REG-059', 'Muhammad Ayoub Mangrio'),
  (60, 4, 'REG-060', 'Ghulam Hyder Unar'),
  (61, 4, 'REG-061', 'Muhammad Rahim Bux Palijo'),
  (62, 4, 'REG-062', 'Abdul Razzaq Dahar'),
  (63, 4, 'REG-063', 'Muhammad Murad Shaikh'),
  (64, 4, 'REG-064', 'Sain Bux Kolachi');

-- LAND: every farmer owns land under exactly one outlet (8 farmers per outlet:
-- farmers 1-8 -> outlet 1, 9-16 -> outlet 2, and so on).
-- Acres follow a repeating pattern from 2.75 to 10.25 so farmers differ in size.
INSERT INTO land_holding (farmer_id, outlet_id, acres)
SELECT id, FLOOR((id - 1) / 8) + 1, 2 + MOD(id, 12) * 0.75 FROM farmer;

-- TURNS: each farmer gets one 3-hour turn per week on his outlet.
--   weekday: farmers rotate over Monday-Thursday, two farmers per day per outlet.
--   odd-numbered farmers  -> 6:00 AM to  9:00 AM (minutes 360-540)
--   even-numbered farmers -> 9:00 AM to 12:00 PM (minutes 540-720)
INSERT INTO turn_slot (id, outlet_id, farmer_id, weekday_no, start_minute, end_minute)
SELECT farmer_id, outlet_id, farmer_id, FLOOR(MOD(farmer_id - 1, 8) / 2) + 1,
  360 + MOD(farmer_id - 1, 2) * 180, 540 + MOD(farmer_id - 1, 2) * 180
FROM land_holding ORDER BY farmer_id;

-- WATER LOGS: one past week of actual water use (the Monday 22 weeks ago).
--   Every 3rd turn runs 15-35 minutes LATE past its end time -> the trigger
--   creates a violation and fines Rs 5 per excess minute.
--   All other turns finish 10 minutes early -> no violation.
SET @week_start = DATE_SUB(CURRENT_DATE, INTERVAL (WEEKDAY(CURRENT_DATE) + 154) DAY);
INSERT INTO water_log
  (slot_id, week_start, farmer_id, scheduled_start, scheduled_end, actual_start, actual_end)
SELECT id, @week_start, farmer_id, starts_at, ends_at, starts_at,
  TIMESTAMPADD(MINUTE, IF(MOD(id, 3) = 0, 15 + MOD(id, 5) * 5, -10), ends_at)
FROM (
  SELECT id, farmer_id,
    TIMESTAMPADD(MINUTE, (weekday_no - 1) * 1440 + start_minute, @week_start) AS starts_at,
    TIMESTAMPADD(MINUTE, (weekday_no - 1) * 1440 + end_minute, @week_start) AS ends_at
  FROM turn_slot
) AS schedule;

-- SWAP REQUESTS (three cases to show every outcome):
--   Request 1: farmer 1 <-> farmer 9, same watercourse   -> approved below
--   Request 2: farmer 2 <-> farmer 17, different watercourses -> stays PENDING (not eligible)
--   Request 3: farmer 3 <-> farmer 4                     -> already REJECTED by officer 1
INSERT INTO swap_request (id, slot_a, slot_b, farmer_a, farmer_b) VALUES
  (1, 1, 9, 1, 9), (2, 2, 17, 2, 17);
INSERT INTO swap_request (id, slot_a, slot_b, farmer_a, farmer_b, status, officer_id, decided_at)
VALUES (3, 3, 4, 3, 4, 'rejected', 1, CURRENT_TIMESTAMP);
COMMIT;

-- Officer 1 (Depalpur) approves request 1.
CALL sp_approve_swap(1, 1);

-- ABIANA RATES: two seasons, billed 140 days ago and 20 days ago.
--   Season 1 = Kharif at Rs 120 per acre
--   Season 2 = Rabi   at Rs 150 per acre
SET @first_issue = CURRENT_DATE - INTERVAL 140 DAY;
SET @second_issue = CURRENT_DATE - INTERVAL 20 DAY;
-- Map dates to seasons, including when the runs cross a calendar year.
INSERT INTO abiana_rate (id, season_year, season, rate_per_acre) VALUES
  (1, YEAR(@first_issue), 'Kharif', 120),
  (2, YEAR(@second_issue), 'Rabi', 150);
-- BILLS: each run creates 64 bills. Each bill is due 30 days after issue.
CALL sp_generate_bills(1, @first_issue, @first_issue + INTERVAL 30 DAY);
CALL sp_generate_bills(2, @second_issue, @second_issue + INTERVAL 30 DAY);

-- PAYMENTS (paid 10 days after each bill is issued):
--   * every farmer whose ID is a multiple of 5 pays NOTHING (these become defaulters);
--   * every farmer whose ID is a multiple of 4 pays HALF of his bill;
--   * everyone else pays the full amount.
CREATE TEMPORARY TABLE seed_payments AS
SELECT id AS bill_id, CONCAT('R-', id) AS receipt_no,
  ROUND((base_amount + penalty_amount) * IF(MOD(farmer_id, 4) = 0, 0.5, 1), 2) AS amount,
  issued_on + INTERVAL 10 DAY AS paid_on
FROM abiana_bill WHERE MOD(farmer_id, 5) <> 0;
INSERT INTO payment (bill_id, receipt_no, amount, paid_on)
SELECT bill_id, receipt_no, amount, paid_on FROM seed_payments;
DROP TEMPORARY TABLE seed_payments;


-- =====================================================================
--  03. REPORTS  (12 questions the department can ask the data)
-- =====================================================================
USE warabandi;

-- 1. WATER SHORTFALL: farmers who get less water than their land entitles them to,
--    worst first. (Each farmer has only one 3-hour turn in the sample data, so
--    everyone shows a shortfall.)
SELECT * FROM v_entitled_vs_allotted WHERE shortfall_hours > 0
ORDER BY shortfall_hours DESC, farmer_id;

-- 2. RECOVERY BY TEHSIL: bills, amount billed, amount collected and recovery %
--    for each tehsil; the weakest recovery is listed first.
SELECT * FROM v_recovery_by_tehsil ORDER BY recovery_pct, tehsil_id;

-- 3. WORST VIOLATORS: the top three farmers by violations in each village and
--    calendar month (ties share a rank).
WITH monthly AS (
  SELECT f.village_id, f.id AS farmer_id, f.full_name,
    DATE_FORMAT(l.actual_start, '%Y-%m') AS usage_month,
    COUNT(*) AS violations, SUM(x.excess_minutes) AS excess_minutes
  FROM violation x JOIN water_log l ON l.id = x.water_log_id
  JOIN farmer f ON f.id = l.farmer_id
  GROUP BY f.village_id, f.id, f.full_name, usage_month
), ranked AS (
  SELECT monthly.*, DENSE_RANK() OVER (
    PARTITION BY village_id, usage_month ORDER BY violations DESC, excess_minutes DESC
  ) AS violation_rank FROM monthly
)
SELECT v.name AS village, ranked.* FROM ranked JOIN village v ON v.id = ranked.village_id
WHERE violation_rank <= 3 ORDER BY village_id, usage_month, violation_rank, farmer_id;

-- 4. DEFAULTERS: farmers more than 90 days overdue who owe more than the
--    threshold below (change 500 to any amount in rupees).
SET @balance_threshold = 500;
SELECT * FROM v_defaulters WHERE overdue_balance > @balance_threshold
ORDER BY overdue_balance DESC, farmer_id;

-- 5. OFFICER APPROVAL RATE: how many swap requests each officer decided and
--    what percentage he approved.
SELECT s.id AS officer_id, s.full_name, COUNT(r.id) AS decisions,
  COUNT(CASE WHEN r.status = 'approved' THEN 1 END) AS approvals,
  ROUND(100 * AVG(r.status = 'approved'), 2) AS approval_pct
FROM staff s LEFT JOIN swap_request r ON r.officer_id = s.id
GROUP BY s.id, s.full_name ORDER BY s.id;

-- 6. OUTLET CAPACITY: hours booked and hours still free on each outlet in a
--    168-hour week.
SELECT o.code, COALESCE(SUM(s.end_minute - s.start_minute), 0) / 60 AS booked_hours,
  168 - COALESCE(SUM(s.end_minute - s.start_minute), 0) / 60 AS unallocated_hours
FROM outlet o LEFT JOIN turn_slot s ON s.outlet_id = o.id
GROUP BY o.id, o.code ORDER BY o.code;

-- 7. BILL BALANCES: for every bill, the amount billed, paid and still
--    outstanding, largest balance first.
SELECT b.id AS bill_id, f.full_name, r.season_year, r.season,
  b.base_amount + b.penalty_amount AS billed, COALESCE(SUM(p.amount), 0) AS paid,
  b.base_amount + b.penalty_amount - COALESCE(SUM(p.amount), 0) AS outstanding
FROM abiana_bill b JOIN farmer f ON f.id = b.farmer_id
JOIN abiana_rate r ON r.id = b.rate_id LEFT JOIN payment p ON p.bill_id = b.id
GROUP BY b.id, f.full_name, r.season_year, r.season ORDER BY outstanding DESC, b.id;

-- 8. PENDING SWAP QUEUE: swap requests waiting for an officer, with a flag
--    showing whether both turns are on the same watercourse (1 = eligible).
SELECT r.id, r.requested_at, a.code AS outlet_a, b.code AS outlet_b,
  a.watercourse_id = b.watercourse_id AS same_watercourse
FROM swap_request r JOIN turn_slot sa ON sa.id = r.slot_a
JOIN turn_slot sb ON sb.id = r.slot_b JOIN outlet a ON a.id = sa.outlet_id
JOIN outlet b ON b.id = sb.outlet_id WHERE r.status = 'pending'
ORDER BY r.requested_at, r.id;

-- 9. TROUBLE OUTLETS: outlets with at least three recorded violations and the
--    total excess minutes, worst first.
SELECT o.code, COUNT(*) AS violations, SUM(x.excess_minutes) AS excess_minutes
FROM violation x JOIN water_log l ON l.id = x.water_log_id
JOIN turn_slot s ON s.id = l.slot_id JOIN outlet o ON o.id = s.outlet_id
GROUP BY o.id, o.code HAVING COUNT(*) >= 3 ORDER BY excess_minutes DESC, o.code;

-- 10. UNSERVED FARMERS: farmers who own land but have no scheduled turn.
--     (Empty in the sample data because everyone has a turn.)
SELECT f.id, f.full_name FROM farmer f
WHERE EXISTS (SELECT 1 FROM land_holding h WHERE h.farmer_id = f.id)
  AND NOT EXISTS (SELECT 1 FROM turn_slot s WHERE s.farmer_id = f.id)
ORDER BY f.id;

-- 11. FINES WAITING FOR THE NEXT BILL: violations not yet added to any bill, per farmer.
--     (Empty in the sample data because all fines were billed in the first run.)
SELECT f.id AS farmer_id, f.full_name, COUNT(*) AS queued_violations,
  SUM(x.penalty_amount) AS queued_amount
FROM violation x JOIN water_log l ON l.id = x.water_log_id
JOIN farmer f ON f.id = l.farmer_id WHERE x.bill_id IS NULL
GROUP BY f.id, f.full_name ORDER BY queued_amount DESC, f.id;

-- 12. CASH COLLECTED BY MONTH: total payments received each month and the
--     running (cumulative) total.
WITH monthly AS (
  SELECT DATE_FORMAT(paid_on, '%Y-%m') AS collection_month, SUM(amount) AS collected
  FROM payment GROUP BY collection_month
)
SELECT collection_month, collected,
  SUM(collected) OVER (ORDER BY collection_month) AS cumulative_collected
FROM monthly ORDER BY collection_month;
