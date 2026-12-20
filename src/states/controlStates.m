function [D] = controlStates(D, C, error, error_val, dt_sec)
% CONTROLSTATES - Return structure of controlled traffic.
%
%   Syntax
%       [D] = CONTROLSTATES(D, C)
%       [D] = CONTROLSTATES(D, C, error, error_val, dt_sec)
%
%   Input Arguments
%      * D as structure, structure of traffic data.
%      * C as structure, structure of traffic data appended with controller intention.
%      * error as double, flag enabling pilot execution error (0 or 1).
%      * error_val as double, pilot execution multiplier when error == 1.
%      * dt_sec as double, simulation time step in seconds (default: 10).
%
%   Output Argument
%      * D as structure, structure of traffic data updated with ATC instructions
%         and post-vectoring resume timers (without altitude teleportation).

if nargin < 3 || isempty(error)
    error = 0;
end
if nargin < 4 || isempty(error_val)
    error_val = 1;
end
if nargin < 5 || isempty(dt_sec)
    dt_sec = 10; % default simulation step [s]
end

if isempty(C)
    return;
end

% Ensure post-vectoring timer and target_fl fields exist on D
if ~isfield(D, 'resume_timer_sec')
    [D.resume_timer_sec] = deal(NaN);
end
if ~isfield(D, 'was_vectored')
    [D.was_vectored] = deal(false);
end
if ~isfield(D, 'target_fl')
    [D.target_fl] = deal(NaN);
end

% Advance countdown timers for all previously vectored aircraft inside sector
for d_i = 1:length(D)
    if D(d_i).inside == 1 && ~isnan(D(d_i).resume_timer_sec) && D(d_i).resume_timer_sec > 0
        D(d_i).resume_timer_sec = max(0, D(d_i).resume_timer_sec - dt_sec);
    end
end

% Vectorized lookup of ICAO24 identifiers in D (replaces per-aircraft strcmp scan)
[in_D, loc_D] = ismember({C.ICAO24}, {D.ICAO24});

for i = 1:length(C)
    if ~in_D(i)
        continue;
    end
    idx_D = loc_D(i);

    has_vel_atc = isfield(C, 'velocity_atc')      && ~isempty(C(i).velocity_atc)      && ~isnan(C(i).velocity_atc);
    has_hdg_atc = isfield(C, 'heading_atc')       && ~isempty(C(i).heading_atc)       && ~isnan(C(i).heading_atc);
    has_fl_atc  = isfield(C, 'flightlevel_atc')   && ~isempty(C(i).flightlevel_atc)   && ~isnan(C(i).flightlevel_atc);
    has_vr_atc  = isfield(C, 'vertical_rate_atc') && ~isempty(C(i).vertical_rate_atc) && ~isnan(C(i).vertical_rate_atc);

    % Update velocity
    if has_vel_atc
        vel_update = C(i).velocity_atc;
        if error == 1
            vel_update = vel_update * error_val;
        end
        D(idx_D).velocity = max(0, vel_update);
    end

    % Update heading
    if has_hdg_atc
        hdg_update = C(i).heading_atc;
        if error == 1
            hdg_update = hdg_update * error_val;
        end
        D(idx_D).heading = mod(hdg_update, 360);
    end

    % Update vertical rate first (so executed level-off vr_update == 0 is known below)
    vr_update = NaN;
    if has_vr_atc
        vr_update = C(i).vertical_rate_atc;
        if error == 1
            vr_update = vr_update * error_val;
        end
        D(idx_D).vertical_rate = vr_update;
        if abs(vr_update) <= 50 && ~has_fl_atc
            D(idx_D).target_fl = NaN;
        end
    end

    % Update flight level / altitude WITHOUT instantaneous teleportation
    if has_fl_atc
        fl_update = C(i).flightlevel_atc;
        if error == 1
            fl_update = fl_update * error_val;
        end
        % Match physical Budapest ACC vertical limits (FL095 - FL660)
        fl_update = max(95, min(660, fl_update));

        % Snap altitude ONLY when leveling off (vr_update == 0) or already within 250 ft
        is_leveling_off = (has_vr_atc && abs(vr_update) <= 50) || ...
                          (abs(D(idx_D).flightlevel - fl_update) <= 2.5);
        if is_leveling_off
            D(idx_D).flightlevel   = fl_update;
            D(idx_D).altitude      = fl_update * 100;
            D(idx_D).vertical_rate = 0;
            D(idx_D).target_fl     = NaN;
        else
            % Set target flight level and align climb/descent sign with target direction
            D(idx_D).target_fl = fl_update;
            vr_mag = abs(D(idx_D).vertical_rate);
            if vr_mag <= 50
                vr_mag = 2000;
            end
            if fl_update > D(idx_D).flightlevel
                D(idx_D).vertical_rate = vr_mag;
            elseif fl_update < D(idx_D).flightlevel
                D(idx_D).vertical_rate = -vr_mag;
            end
        end
    end

    % Post-vectoring resume timer management
    is_resume   = isfield(C, 'is_resume_req') && ~isempty(C(i).is_resume_req) && ...
                  ~isnan(C(i).is_resume_req) && logical(C(i).is_resume_req);
    is_approved = isfield(C, 'ATC_approval')  && ~isempty(C(i).ATC_approval) && ...
                  ~isnan(C(i).ATC_approval) && C(i).ATC_approval == 1;

    if is_resume
        if is_approved
            % Aircraft resumed own navigation toward exit target: clear timer
            D(idx_D).resume_timer_sec = NaN;
            if isfield(D, 'was_vectored'), D(idx_D).was_vectored = false; end
        else
            % Resume request denied due to traffic: retry in 1 minute (60 s)
            D(idx_D).resume_timer_sec = 60;
        end
    elseif has_hdg_atc && ~is_approved
        % ATC issued a conflict-resolution vector: start/reset 5-min (300 s) simulation timer
        D(idx_D).resume_timer_sec = 300;
        if isfield(D, 'was_vectored'), D(idx_D).was_vectored = true; end
    end
end

% Clear transient per-step request and ATC command fields on all aircraft in D
% so instructions are neither re-counted nor re-perturbed in subsequent steps.
transient_empty = {'heading_atc', 'velocity_atc', 'flightlevel_atc', 'vertical_rate_atc', ...
    'heading_req', 'velocity_req', 'flightlevel_req', 'vertical_rate_req', ...
    'ATC_approval'};
for f = 1:numel(transient_empty)
    if isfield(D, transient_empty{f})
        [D.(transient_empty{f})] = deal([]);
    end
end
if isfield(D, 'is_resume_req')
    [D.is_resume_req] = deal(false);
end
end
