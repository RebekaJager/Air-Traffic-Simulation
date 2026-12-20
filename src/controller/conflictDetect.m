function [CM, T_los] = conflictDetect(D, varargin)

% CONFLICTDETECT - Part of Control Agent. Produces an n x n Conflict Matrix,
%   where n is the number of aircraft in D. CM is a symmetric matrix, where
%   elements represent the assigned conflict category between the aircraft
%   corresponding to the respective row and column indices in D. Conflict
%   category is based on the specified look ahead time:
%       0 - no conflict, or undefined
%       1 - same level, crossing conflict
%       2 - level crossing conflict, in vertical motion
%       3 - level crossing conflict, not in vertical motion (if request
%           fields exist)
%   Uses exact 3D continuous-time interval overlap with target_fl capping.
%   for details see: https://skybrary.aero/articles/conflict-solving
%
%   Syntax
%       [CM] = CONFLICTDETECT(D)
%       [CM, T_los] = CONFLICTDETECT(D, look_ahead_time)
%       [CM, T_los] = CONFLICTDETECT(D, look_ahead_time, h_sep_nm, v_sep_ft)
%       [CM, T_los] = CONFLICTDETECT(D, look_ahead_time, h_sep_nm, v_sep_ft, focus_idx)
%
%   Input Arguments
%      * D as struct, structure of traffic data.
%      * look_ahead_time as double, look-ahead-time in minutes (default: 2).
%      * h_sep_nm as double, horizontal separation threshold [NM] (default: 5).
%      * v_sep_ft as double, vertical separation threshold [ft] (default: 1000).
%      * focus_idx as double, optional aircraft indices to check against all
%        others (O(n) incremental check for conflictSolve).
%
%   Output Arguments
%      * CM as double, conflict matrix (symmetric matrix).
%      * T_los as double, earliest time to loss of separation [min] (inf if none).

look_ahead_time = 2;
h_sep_nm        = 5;
v_sep_ft        = 1000;
focus_idx       = [];

if nargin >= 2 && ~isempty(varargin{1}), look_ahead_time = varargin{1}; end
if nargin >= 3 && ~isempty(varargin{2}), h_sep_nm        = varargin{2}; end
if nargin >= 4 && ~isempty(varargin{3}), v_sep_ft        = varargin{3}; end
if nargin >= 5 && ~isempty(varargin{4}), focus_idx       = varargin{4}(:)'; end

n = length(D);
CM = zeros(n, n);
T_los = inf(n, n);
if n < 2
    return;
end

% Pre-extract arrays once outside the loop (avoids O(n^2) struct overhead)
R_earth   = 6371000;
lat_rad   = deg2rad([D.latitude]);
lon_rad   = deg2rad([D.longitude]);
hdg_rad   = deg2rad([D.heading]);
v         = [D.velocity];
alt       = [D.altitude];
fl        = [D.flightlevel];
vr        = [D.vertical_rate];

cos_lat   = cos(lat_rad);
Vx        = v .* sin(hdg_rad);
Vy        = v .* cos(hdg_rad);
Y         = R_earth .* lat_rad;

h_sep_m2  = (h_sep_nm * 1852)^2;
t_max_sec = look_ahead_time * 60;

has_owned = isfield(D, 'is_owned');
if has_owned
    is_owned = logical([D.is_owned]);
end

tgt_alt = nan(1, n);
if isfield(D, 'target_fl')
    for k = 1:n
        tv = D(k).target_fl;
        if ~isempty(tv) && ~isnan(tv)
            tgt_alt(k) = tv * 100;
        end
    end
end

has_fl_req = isfield(D, 'flightlevel_req');
req_fl = fl;
if has_fl_req
    for k = 1:n
        rv = D(k).flightlevel_req;
        if ~isempty(rv) && ~isnan(rv) && rv ~= 0
            req_fl(k) = rv;
        end
    end
end

% Build pair iteration list: full upper triangle or O(n) focus rows
if isempty(focus_idx)
    i_list = 1:n;
else
    i_list = unique(focus_idx);
end

for ii = 1:length(i_list)
    i = i_list(ii);
    if isempty(focus_idx)
        j_start = i + 1;
    else
        j_start = 1;
    end
    
    for j = j_start:n
        if j == i
            continue;
        end
        if has_owned && ~is_owned(i) && ~is_owned(j)
            continue;
        end
        % Skip already-evaluated unordered pair when focus_idx has >1 aircraft
        if ~isempty(focus_idx) && j < i && any(i_list == j)
            continue;
        end
        
        % Fast vertical reject when both aircraft are strictly level
        both_level = (abs(vr(i)) < 1e-6) && (abs(vr(j)) < 1e-6);
        if both_level && abs(alt(i) - alt(j)) >= v_sep_ft
            % Only Type 3 remains possible if a flightlevel_req exists
            if ~has_fl_req || (req_fl(i) == fl(i) && req_fl(j) == fl(j))
                continue;
            end
        end
        
        % --- Horizontal interval [t_h_in, t_h_out] where dist(t) < h_sep ---
        cos_mid = 0.5 * (cos_lat(i) + cos_lat(j));
        dx = R_earth * (lon_rad(i) - lon_rad(j)) * cos_mid;
        dy = Y(i) - Y(j);
        dvx = Vx(i) - Vx(j);
        dvy = Vy(i) - Vy(j);
        
        a = dvx * dvx + dvy * dvy;
        c = dx * dx + dy * dy - h_sep_m2;
        if a < 1e-8
            if c >= 0
                continue;
            end
            t_h_in_s  = 0;
            t_h_out_s = t_max_sec;
        else
            b = 2 * (dx * dvx + dy * dvy);
            disc = b * b - 4 * a * c;
            if disc <= 0
                continue;
            end
            sq = sqrt(disc);
            t1 = (-b - sq) / (2 * a);
            t2 = (-b + sq) / (2 * a);
            t_h_in_s  = max(0, t1);
            t_h_out_s = min(t_max_sec, t2);
            if t_h_in_s >= t_h_out_s
                continue;
            end
        end
        
        t_h_in_min  = t_h_in_s / 60;
        t_h_out_min = t_h_out_s / 60;
        
        % --- Vertical overlap inside [t_h_in_min, t_h_out_min] (target_fl capped) ---
        [v_hit, t_hit] = vertical_overlap(alt(i), vr(i), tgt_alt(i), ...
                                          alt(j), vr(j), tgt_alt(j), ...
                                          t_h_in_min, t_h_out_min, v_sep_ft);
        if v_hit
            if abs(vr(i)) < 200 && abs(vr(j)) < 200
                CM(i, j) = 1; % Type 1 (same level conflict)
            else
                CM(i, j) = 2; % Type 2 (at least one aircraft is changing level)
            end
            CM(j, i)    = CM(i, j);
            T_los(i, j) = t_hit;
            T_los(j, i) = t_hit;
        elseif has_fl_req && (req_fl(i) ~= fl(i) || req_fl(j) ~= fl(j))
            % Type 3: requested level crosses the other aircraft's level band
            min_i = min(fl(i), req_fl(i)); max_i = max(fl(i), req_fl(i));
            min_j = min(fl(j), req_fl(j)); max_j = max(fl(j), req_fl(j));
            if (max_i + 10 > min_j) && (max_j + 10 > min_i)
                CM(i, j)    = 3;
                CM(j, i)    = 3;
                T_los(i, j) = t_h_in_min;
                T_los(j, i) = t_h_in_min;
            end
        end
    end
end
end

function [hit, t_hit] = vertical_overlap(alt_i, vr_i, tgt_i, alt_j, vr_j, tgt_j, t0, t1, v_sep_ft)
% Check if |z_i(t) - z_j(t)| < v_sep_ft anywhere inside [t0, t1] (minutes)
hit   = false;
t_hit = inf;

% Split [t0, t1] at level-off breakpoints so each sub-interval is strictly linear
bp = [t0, t1];
if ~isnan(tgt_i) && abs(vr_i) > 1e-6
    tl_i = (tgt_i - alt_i) / vr_i;
    if tl_i > t0 && tl_i < t1
        bp(end+1) = tl_i;
    end
end
if ~isnan(tgt_j) && abs(vr_j) > 1e-6
    tl_j = (tgt_j - alt_j) / vr_j;
    if tl_j > t0 && tl_j < t1
        bp(end+1) = tl_j;
    end
end
if length(bp) > 2
    bp = sort(bp);
end

for s = 1:(length(bp) - 1)
    ta = bp(s);
    tb = bp(s + 1);
    dt = tb - ta;
    if dt <= 0
        continue;
    end
    za_i = alt_at_time(alt_i, vr_i, tgt_i, ta);
    zb_i = alt_at_time(alt_i, vr_i, tgt_i, tb);
    za_j = alt_at_time(alt_j, vr_j, tgt_j, ta);
    zb_j = alt_at_time(alt_j, vr_j, tgt_j, tb);
    
    dz_a = za_i - za_j;
    vz   = ((zb_i - zb_j) - dz_a) / dt;
    
    if abs(vz) < 1e-9
        if abs(dz_a) < v_sep_ft
            hit   = true;
            t_hit = ta;
            return;
        end
    else
        u1    = (-v_sep_ft - dz_a) / vz;
        u2    = ( v_sep_ft - dz_a) / vz;
        u_in  = max(0, min(u1, u2));
        u_out = min(dt, max(u1, u2));
        if u_in < u_out
            hit   = true;
            t_hit = ta + u_in;
            return;
        end
    end
end
end

function z = alt_at_time(alt0, vr, tgt, t)
% Project altitude at time t [min], stopping at tgt once reached
if ~isnan(tgt) && abs(vr) > 1e-6
    t_lvl = (tgt - alt0) / vr;
    if t_lvl <= 0
        z = alt0;
    elseif t >= t_lvl
        z = tgt;
    else
        z = alt0 + vr * t;
    end
else
    z = alt0 + vr * t;
end
end
