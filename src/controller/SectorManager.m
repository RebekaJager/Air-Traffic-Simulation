function [C_out, WorkloadLog] = SectorManager(C_in, ActiveSectors, enable_errors, params)
% SECTORMANAGER - Distributes traffic among active sectors and applies ATC logic.
%   Acts as the executive layer below the SV Agent. It filters the global
%   traffic into localized sector traffic, calls the conflict detection and
%   resolution algorithms for each sector independently, and merges the
%   resulting ATC instructions back into the global traffic structure.
%
%   Syntax
%       [C_out] = SECTORMANAGER(C_in, ActiveSectors)
%       [C_out, WorkloadLog] = SECTORMANAGER(C_in, ActiveSectors, enable_errors)
%       [C_out, WorkloadLog] = SECTORMANAGER(C_in, ActiveSectors, enable_errors, params)
%
%   Input Arguments
%      * C_in as struct, structure of the global traffic data, typically
%         already appended with pilot requests.
%      * ActiveSectors as struct array, the operational sectors provided
%         by the SVAgent (containing MergedShape, LowerFL, UpperFL).
%      * enable_errors as boolean for enabling human error in controller
%         instructions
%      * params as struct, error model parameters (see DEFAULTERRORPARAMS).
%         Optional; defaults are used if omitted. Individual differences
%         (m_P, m_W) are tied to the sector (controller position) and are
%         reproducible from params.seed.
%
%   Output Arguments
%      * C_out as struct, structure of global traffic data appended with
%         the aggregated ATC instructions from all local sector controllers.

if nargin < 3
    enable_errors = false; % Default: no error (for baseline run)
end
if nargin < 4 || isempty(params)
    params = defaultErrorParams();
else
    params = defaultErrorParams(params);   % fill in missing fields
end
WorkloadLog = struct('SectorName', {}, 'Workload', {});
C_out = C_in;
if ~isfield(C_out, 'target_fl')
    [C_out.target_fl] = deal(NaN);
end

if isempty(C_in) || isempty(ActiveSectors)
    return;
end

for k = 1:length(ActiveSectors) % iterate through active sectors
    sec = ActiveSectors(k);

    % vertical direction
    idx_vert_strict = [C_out.flightlevel] >= sec.LowerFL & [C_out.flightlevel] < sec.UpperFL;
    idx_vert_buffer = [C_out.flightlevel] >= (sec.LowerFL - 20) & [C_out.flightlevel] <= (sec.UpperFL + 20);

    % horizontal direction
    pts = geopointshape([C_out.latitude], [C_out.longitude]);
    in_strict = false(1, length(C_out));
    in_buffer_zone = false(1, length(C_out));

    if any(idx_vert_strict)
        in_strict(idx_vert_strict) = isinterior(sec.MergedShape, pts(idx_vert_strict));
    end
    if any(idx_vert_buffer)
        in_buffer_zone(idx_vert_buffer) = isinterior(sec.BufferedShape, pts(idx_vert_buffer)) & ~in_strict(idx_vert_buffer);
    end

    idx_owned = idx_vert_strict & in_strict;
    idx_buf   = idx_vert_buffer & in_buffer_zone;

    idx_both = find(idx_owned | idx_buf);
    D_sec = C_out(idx_both);

    for i = 1:length(idx_both)
        D_sec(i).is_owned = idx_owned(idx_both(i));
    end


    if ~isempty(D_sec) && any([D_sec.is_owned])

        % calculate workload
        sector_name = sec.SectorName;
        [~, W_smooth] = calculateWorkload(D_sec, sector_name, params);

        % record for output
        WorkloadLog(end+1).SectorName = sector_name;
        WorkloadLog(end).Workload = W_smooth;

        % Apply already-assigned *_atc instructions from upstream sectors before detection
        D_sec_pred = D_sec;
        for idx_p = 1:length(D_sec_pred)
            if isfield(D_sec_pred, 'heading_atc') && ~isempty(D_sec_pred(idx_p).heading_atc)
                D_sec_pred(idx_p).heading = mod(D_sec_pred(idx_p).heading_atc, 360);
            end
            if isfield(D_sec_pred, 'velocity_atc') && ~isempty(D_sec_pred(idx_p).velocity_atc)
                D_sec_pred(idx_p).velocity = D_sec_pred(idx_p).velocity_atc;
            end
            if isfield(D_sec_pred, 'vertical_rate_atc') && ~isempty(D_sec_pred(idx_p).vertical_rate_atc)
                D_sec_pred(idx_p).vertical_rate = D_sec_pred(idx_p).vertical_rate_atc;
            end
            if isfield(D_sec_pred, 'flightlevel_atc') && ~isempty(D_sec_pred(idx_p).flightlevel_atc)
                cmd_fl = D_sec_pred(idx_p).flightlevel_atc;
                is_lvl_off = isfield(D_sec_pred, 'vertical_rate_atc') && ...
                    ~isempty(D_sec_pred(idx_p).vertical_rate_atc) && ...
                    abs(D_sec_pred(idx_p).vertical_rate_atc) <= 50;
                if is_lvl_off
                    D_sec_pred(idx_p).flightlevel   = cmd_fl;
                    D_sec_pred(idx_p).altitude      = cmd_fl * 100;
                    D_sec_pred(idx_p).vertical_rate = 0;
                    D_sec_pred(idx_p).target_fl     = NaN;
                else
                    D_sec_pred(idx_p).target_fl = cmd_fl;
                    if cmd_fl > D_sec_pred(idx_p).flightlevel
                        D_sec_pred(idx_p).vertical_rate = 2000;
                    elseif cmd_fl < D_sec_pred(idx_p).flightlevel
                        D_sec_pred(idx_p).vertical_rate = -2000;
                    end
                end
            end
        end

        % detect and solve conflicts in sector
        CM_sec = conflictDetect(D_sec_pred, 5);
        C_sec_solved = conflictSolve(CM_sec, D_sec, params.dt_sec);

        % apply error rate
        if enable_errors
            % individual traits of the controller working this sector
            traits = getControllerTraits(sector_name, params);
            % error probability per instruction, in [0,1]
            dyn_error = errorProbability(W_smooth, params, traits);

            % apply error ONLY to owned aircraft
            for i = 1:length(C_sec_solved)
                if C_sec_solved(i).is_owned && rand() < dyn_error

                    % 1. Heading clearance (perturb the signed turn angle delta_hdg)
                    if isfield(C_sec_solved, 'heading_atc') && ~isempty(C_sec_solved(i).heading_atc)
                        pert_h   = params.M_error * (2 * rand() - 1);
                        curr_hdg = C_sec_solved(i).heading;
                        cmd_hdg  = C_sec_solved(i).heading_atc;
                        % Shortest signed turn angle in [-180, +180] deg
                        turn_deg = mod((cmd_hdg - curr_hdg + 180), 360) - 180;
                        err_turn_deg = turn_deg * (1 + pert_h);
                        C_sec_solved(i).heading_atc = mod(curr_hdg + err_turn_deg, 360);
                    end

                    % 2. Flight level clearance (discrete RVSM 10 FL grid: perturb delta_FL, min +/- 10 FL step)
                    % Only perturb actual level-change clearances, not level-off commands (vr_atc == 0)
                    is_level_off_cmd = isfield(C_sec_solved, 'vertical_rate_atc') && ...
                                       ~isempty(C_sec_solved(i).vertical_rate_atc) && ...
                                       abs(C_sec_solved(i).vertical_rate_atc) <= 50;
                    if isfield(C_sec_solved, 'flightlevel_atc') && ~isempty(C_sec_solved(i).flightlevel_atc) && ~is_level_off_cmd
                        pert_fl  = params.M_error * (2 * rand() - 1);
                        curr_fl  = round(C_sec_solved(i).flightlevel / 10) * 10;
                        cmd_fl   = C_sec_solved(i).flightlevel_atc;
                        delta_fl = cmd_fl - curr_fl;
                        err_delta_fl = round((delta_fl * (1 + pert_fl)) / 10) * 10;
                        % Ensure an actual error event shifts by at least +/- 1 RVSM level (10 FL)
                        if err_delta_fl == delta_fl
                            err_delta_fl = delta_fl + sign(pert_fl + eps) * 10;
                        end
                        fl_err = curr_fl + err_delta_fl;
                        C_sec_solved(i).flightlevel_atc = max(120, min(400, fl_err));
                    end

                    % 3. Speed clearance (ratio scale -> multiplicative perturbation)
                    if isfield(C_sec_solved, 'velocity_atc') && ~isempty(C_sec_solved(i).velocity_atc)
                        pert_v = params.M_error * (2 * rand() - 1);
                        C_sec_solved(i).velocity_atc = max(0, C_sec_solved(i).velocity_atc * (1 + pert_v));
                    end

                    % 4. Vertical rate clearance (ratio scale -> multiplicative perturbation)
                    if isfield(C_sec_solved, 'vertical_rate_atc') && ~isempty(C_sec_solved(i).vertical_rate_atc)
                        pert_vr = params.M_error * (2 * rand() - 1);
                        C_sec_solved(i).vertical_rate_atc = C_sec_solved(i).vertical_rate_atc * (1 + pert_vr);
                    end
                end
            end
        end

        % synchronize to global structure
        calls_solved = {C_sec_solved([C_sec_solved.is_owned] == true).callsign};
        calls_main = {C_out.callsign};
        [Lia, Locb] = ismember(calls_solved, calls_main);

        idx_solved_filtered = find(Lia);
        idx_main = Locb(Lia);

        if ~isempty(idx_solved_filtered)
            atc_fields = {'heading_atc', 'flightlevel_atc', 'velocity_atc', 'vertical_rate_atc', 'ATC_approval'};
            for f = 1:length(atc_fields)
                field = atc_fields{f};
                if isfield(C_sec_solved, field)
                    for i = 1:length(idx_solved_filtered)

                        c_idx = find(strcmp({C_sec_solved.callsign}, calls_main{idx_main(i)}));

                        if ~isempty(c_idx)
                            c_idx = c_idx(1);

                            % add resolution instruction
                            if ~isempty(C_sec_solved(c_idx).(field))
                                C_out(idx_main(i)).(field) = C_sec_solved(c_idx).(field);
                            end
                        end
                    end
                end
            end
        end

    end
end
end


function traits = getControllerTraits(sector_name, params)
% GETCONTROLLERTRAITS - Individual multipliers of the controller at a sector.
%   m_P ~ Lognormal(0, sigma_P), m_W ~ Lognormal(0, sigma_W), median = 1.
%   The draw depends only on (params.seed, sector_name), so a controller
%   keeps the same traits for the whole run and across parameter sweeps
%   (common random numbers), and the global rand() stream is not consumed.
persistent cache
if isempty(cache)
    cache = containers.Map('KeyType', 'char', 'ValueType', 'any');
end
key = sprintf('%d|%g|%g|%s', params.seed, params.sigma_P, params.sigma_W, sector_name);
if isKey(cache, key)
    traits = cache(key);
    return;
end
name_code = sum(double(sector_name) .* (1:numel(sector_name)));
s = mod(params.seed * 1000003 + name_code, 2^32 - 1);
stream = RandStream('mt19937ar', 'Seed', s);
z = randn(stream, 1, 2);
traits.m_P = exp(params.sigma_P * z(1));
traits.m_W = exp(params.sigma_W * z(2));
cache(key) = traits;
end
