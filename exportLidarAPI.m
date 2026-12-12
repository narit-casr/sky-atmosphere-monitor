% exportLidarAPI.m
%
% STANDALONE SCRIPT. MATLAB R2018b compatible (Linux).
% TSRI ST 2571, Activity 1 prototype -- public static API for the Chiang Mai
% (Princess Sirindhorn AstroPark) miniMPL LiDAR PBL height.
%
% Reads the monthly archives written by downloadLidarPBL.m
%   <rootDir>/LIDAR_PBL/LIDAR_PBL_YYYYMM.csv  (code, timeLocal, pbl_m, ...)
% and writes static files into the dashboard folder, which publishDashboard.sh
% copies to GitHub Pages as they are:
%   <rootDir>/dashboard/api/v1/lidar/chiangmai/
%     index.json     site, variable, units, method and citation, list of months
%     latest.json    most recent valid PBL height
%     recent.json    last RECENT_H hours (5-min values)
%     YYYY-MM.json   one month, columnar: time[], pbl_height_m[]
%     YYYY-MM.csv    one month: time,pbl_height_m
% Times are ISO 8601 local time with offset (e.g. 2026-12-08T11:40:00+07:00);
% missing or out-of-range values are null (JSON) / empty (CSV).
% Public URL: https://narit-casr.github.io/sky-atmosphere-monitor/api/v1/lidar/chiangmai/
%
% Only the current and previous month files are rewritten each cycle (older
% months are written once, or again if missing).
%
% RUNS IN THE BACKGROUND (RUN_IN_BACKGROUND = true): hourly at :40, before the
% dashboard export (:45) and publication.
% TO STOP: stopPlatformTimers

clear; clc;
%% ============================ CONFIG =======================================
cfg.rootDir    = '/media/arun/Seagate Backup Plus Drive/TSRI_ST_71/Activity1_Platform';
cfg.archiveDir = fullfile(cfg.rootDir, 'LIDAR_PBL');
cfg.apiDir     = fullfile(cfg.rootDir, 'dashboard', 'api', 'v1', 'lidar', 'chiangmai');
cfg.SITE_CODE  = 'astropark';                 % code in the archive
cfg.BASE_URL   = 'https://narit-casr.github.io/sky-atmosphere-monitor/api/v1/lidar/chiangmai/';

cfg.SITE = struct('id', 'chiangmai', ...
    'name', 'Princess Sirindhorn AstroPark, Chiang Mai, Thailand', ...
    'latitude', 18.853209, 'longitude', 98.958931, ...
    'instrument', 'Micro Pulse LiDAR (miniMPL), NARIT', ...
    'operator', 'Center for Atmospheric Science Research (CASR), National Astronomical Research Institute of Thailand (NARIT)');
cfg.METHOD   = ['Temperature-constrained Haar wavelet covariance transform (near-real-time ' ...
                'retrieval, Level 2 Release 03)'];
cfg.CITATION = ['Macatangay, R. C., et al. (2025), Atmos. Meas. Tech., 18, 4347-4356, ' ...
                'https://doi.org/10.5194/amt-18-4347-2025'];
cfg.LICENSE  = '';                            % e.g. 'CC BY 4.0'; '' = not stated
cfg.CONTACT  = 'ronald@narit.or.th';

cfg.UTC_OFFSET = '+07:00';                    % archive times are Thai local time
cfg.RANGE_M    = [0 6000];                    % physically plausible PBL height, m AGL
cfg.RECENT_H   = 72;

cfg.RUN_IN_BACKGROUND = true;
cfg.RUN_MINUTE = 40;
% ===========================================================================

if ~exist(cfg.apiDir, 'dir'), mkdir(cfg.apiDir); end
cfg.logFile = fullfile(cfg.archiveDir, 'api_log.txt');

timerName = 'LidarAPITimer';
existingTimer = timerfind('Name', timerName);
if ~isempty(existingTimer)
    fprintf('A LiDAR API timer is already running. Stopping and replacing it.\n');
    stop(existingTimer);
    delete(existingTimer);
end

runApiCycleSafe(cfg);

if cfg.RUN_IN_BACKGROUND
    nowLocal = datetime('now');
    nextRun = dateshift(nowLocal, 'start', 'hour') + minutes(cfg.RUN_MINUTE);
    if nextRun <= nowLocal, nextRun = nextRun + hours(1); end
    apiTimer = timer( ...
        'Name', timerName, ...
        'ExecutionMode', 'fixedRate', ...
        'Period', 3600, ...
        'StartDelay', max(1, round(seconds(nextRun - nowLocal))), ...
        'BusyMode', 'drop', ...
        'TimerFcn', @(~,~) runApiCycleSafe(cfg), ...
        'ErrorFcn', @(~,evt) fprintf('LiDAR API timer error: %s\n', evt.Data.message));
    start(apiTimer);
    fprintf('\nLiDAR API export is now running in the background.\n');
    fprintf('Hourly at :%02d (next run at %s).\n', cfg.RUN_MINUTE, datestr(nextRun, 'HH:MM'));
    fprintf('To stop it, run:  stopPlatformTimers\n\n');
end


%% ============================ LOCAL FUNCTIONS ===============================

function runApiCycleSafe(cfg)
try
    runApiCycle(cfg);
catch ME
    fprintf('[%s] LiDAR API export failed: %s\n', datestr(now), ME.message);
    writeLog(cfg.logFile, sprintf('%s | ERROR | %s', datestr(now), ME.message));
end
end


function runApiCycle(cfg)
d = dir(fullfile(cfg.archiveDir, 'LIDAR_PBL_*.csv'));
names = sort({d.name});
months = {};
nowL = datetime('now');
curM = dateshift(nowL, 'start', 'month');
allT = datetime.empty(0, 1); allV = [];
for k = 1:numel(names)
    tok = regexp(names{k}, '^LIDAR_PBL_(\d{4})(\d{2})\.csv$', 'tokens', 'once');
    if isempty(tok), continue; end
    mStart = datetime(str2double(tok{1}), str2double(tok{2}), 1);
    ym = sprintf('%s-%s', tok{1}, tok{2});
    [t, v] = readMonth(fullfile(cfg.archiveDir, names{k}), cfg);
    if isempty(t), continue; end
    months{end+1} = ym; %#ok<AGROW>
    fJ = fullfile(cfg.apiDir, [ym '.json']);
    fC = fullfile(cfg.apiDir, [ym '.csv']);
    if mStart >= curM - calmonths(1) || ~exist(fJ, 'file') || ~exist(fC, 'file')
        M = struct('site', cfg.SITE.id, 'variable', 'pbl_height', 'units', 'm above ground level', ...
                   'month', ym, 'time_zone', cfg.UTC_OFFSET, 'n', numel(t), ...
                   'time', {isoTimes(t, cfg)}, 'pbl_height_m', v);
        writeText(fJ, jsonencode(M));
        writeText(fC, csvText(t, v, cfg));
    end
    if mStart >= curM - calmonths(1)
        allT = [allT; t]; allV = [allV; v]; %#ok<AGROW>
    end
end
if isempty(months)
    writeLog(cfg.logFile, sprintf('%s | no archive data', datestr(now)));
    return
end

% recent.json: last RECENT_H hours
sel = allT >= nowL - hours(cfg.RECENT_H);
R = struct('site', cfg.SITE.id, 'variable', 'pbl_height', 'units', 'm above ground level', ...
           'hours', cfg.RECENT_H, 'time_zone', cfg.UTC_OFFSET, 'n', sum(sel), ...
           'time', {isoTimes(allT(sel), cfg)}, 'pbl_height_m', allV(sel));
writeText(fullfile(cfg.apiDir, 'recent.json'), jsonencode(R));

% latest.json: newest valid value
iv = find(~isnan(allV), 1, 'last');
L = struct('site', cfg.SITE.id, 'variable', 'pbl_height', 'units', 'm above ground level', ...
           'time', '', 'pbl_height_m', NaN, 'age_minutes', NaN);
if ~isempty(iv)
    L.time = isoTimes(allT(iv), cfg);  L.time = L.time{1};
    L.pbl_height_m = allV(iv);
    L.age_minutes = round(minutes(nowL - allT(iv)));
end
writeText(fullfile(cfg.apiDir, 'latest.json'), jsonencode(L));

% index.json: metadata and endpoints
ep = struct( ...
    'latest',  [cfg.BASE_URL 'latest.json'], ...
    'recent',  [cfg.BASE_URL 'recent.json'], ...
    'monthly_json', [cfg.BASE_URL '{YYYY-MM}.json'], ...
    'monthly_csv',  [cfg.BASE_URL '{YYYY-MM}.csv']);
I = struct('api_version', 'v1', 'generated', [datestr(nowL, 'yyyy-mm-ddTHH:MM:SS') cfg.UTC_OFFSET], ...
    'site', cfg.SITE, 'variable', struct('name', 'pbl_height', 'units', 'm above ground level', ...
        'resolution_minutes', 5, 'valid_range_m', cfg.RANGE_M, 'method', cfg.METHOD), ...
    'time_zone', cfg.UTC_OFFSET, 'update', 'archived every 10 min, published hourly', ...
    'citation', cfg.CITATION, 'contact', cfg.CONTACT, 'endpoints', ep, 'months', {months});
if ~isempty(cfg.LICENSE), I.license = cfg.LICENSE; end
writeText(fullfile(cfg.apiDir, 'index.json'), jsonencode(I));

msg = sprintf('%d month(s), latest %s', numel(months), L.time);
writeLog(cfg.logFile, sprintf('%s | %s', datestr(now), msg));
fprintf('[%s] LiDAR API: %s\n', datestr(now), msg);
end


function [t, v] = readMonth(fn, cfg)
% Archive rows of SITE_CODE -> times and PBL height (m, NaN if missing/out of range)
t = datetime.empty(0, 1); v = [];
fid = fopen(fn, 'r', 'n', 'UTF-8');
if fid == -1, return; end
fgetl(fid);
C = textscan(fid, '%s %s %f %*[^\n]', 'Delimiter', ',', 'Whitespace', '');
fclose(fid);
keep = strcmp(C{1}, cfg.SITE_CODE);
if ~any(keep), return; end
t = datetime(C{2}(keep), 'InputFormat', 'yyyy-MM-dd HH:mm:ss');
v = C{3}(keep);
v(v < cfg.RANGE_M(1) | v > cfg.RANGE_M(2)) = NaN;
v = round(v);
[t, ia] = unique(t, 'last');
v = v(ia);
end


function c = isoTimes(t, cfg)
if isempty(t), c = {}; return; end
c = cellstr(strcat(datestr(t, 'yyyy-mm-ddTHH:MM:SS'), cfg.UTC_OFFSET));
end


function s = csvText(t, v, cfg)
ts = isoTimes(t, cfg);
vs = arrayfun(@(x) sprintf('%d', x), v, 'UniformOutput', false);
vs(isnan(v)) = {''};
rows = strcat(ts, ',', vs);
s = sprintf('time,pbl_height_m\n%s', sprintf('%s\n', rows{:}));
end


function writeText(fn, s)
tmp = [fn '.tmp'];
fid = fopen(tmp, 'w', 'n', 'UTF-8');
fwrite(fid, s, 'char');
fclose(fid);
movefile(tmp, fn, 'f');
end


function writeLog(logFile, msg)
fid = fopen(logFile, 'a');
if fid ~= -1
    fprintf(fid, '%s\n', msg);
    fclose(fid);
end
end
