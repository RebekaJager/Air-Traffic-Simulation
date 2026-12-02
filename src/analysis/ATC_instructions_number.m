function [n] = ATC_instructions_number(C)
% ATC_INSTRUCTIONS_NUMBER - Count the number of active ATC clearances
%   (speed, heading, flight level, or vertical rate) issued in the current
%   simulation step without double-counting paired FL/vertical-rate commands.
%
%   Syntax
%       [n] = ATC_INSTRUCTIONS_NUMBER(C)
%
%   Input Argument
%       * C as structure, traffic state output of SectorManager / conflictSolve
%
%   Output Argument
%       * n as double, number of issued ATC clearance events

n = 0;

if isempty(C)
    return;
end

has_vel = isfield(C, 'velocity_atc');
has_hdg = isfield(C, 'heading_atc');
has_fl  = isfield(C, 'flightlevel_atc');
has_vr  = isfield(C, 'vertical_rate_atc');

for i = 1 : length(C)
    if has_vel && ~isempty(C(i).velocity_atc)
        n = n + 1;
    end
    if has_hdg && ~isempty(C(i).heading_atc)
        n = n + 1;
    end
    % Count flight level and vertical rate clearance once if issued together
    fl_issued = has_fl && ~isempty(C(i).flightlevel_atc);
    vr_issued = has_vr && ~isempty(C(i).vertical_rate_atc);
    if fl_issued || vr_issued
        n = n + 1;
    end
end

end
