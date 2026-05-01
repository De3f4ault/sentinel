-- SENTINEL — Seed: Test Assets
-- Vehicles and UAV for each tenant. Matches breach_scenario.nmea geography.

INSERT INTO assets (id, tenant_id, name, callsign, asset_type, source) VALUES
-- ALPHA assets (ground vehicles + UAV)
('aa000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000001', 'Alpha Vehicle 01', 'ALPHA-V01', 'vehicle', 'gps_daemon'),
('aa000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000001', 'Alpha Vehicle 02', 'ALPHA-V02', 'vehicle', 'gps_daemon'),
('aa000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000001', 'Alpha UAV 01',     'ALPHA-UAV-01', 'uav', 'gps_daemon'),
-- BRAVO asset (the one that breaches)
('bb000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000002', 'Bravo Vehicle 01', 'BRAVO-V01', 'vehicle', 'gps_daemon');
