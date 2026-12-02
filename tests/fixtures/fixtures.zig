//! Test fixtures embedded for unit tests (`@import("fixtures")`).
pub const crn_pdb = @embedFile("1crn.pdb");
/// 1crn with residues 10-13 removed: one chain break (9 -> 14).
pub const crn_gap_pdb = @embedFile("1crn_gap.pdb");
pub const crn_cif = @embedFile("1crn.cif");
pub const f2b_cif = @embedFile("5f2b.cif");
pub const ethanol_sdf = @embedFile("ethanol.sdf");
pub const benzene_mol2 = @embedFile("benzene.mol2");
/// Alanine dipeptide (22 atoms): topology and the same 501-frame trajectory in three
/// formats, from mdtraj's test data (tests/data/frame0.*; LGPL-2.1, used for tests only).
pub const ala2_pdb = @embedFile("ala2.pdb");
pub const ala2_xtc = @embedFile("ala2.xtc");
pub const ala2_dcd = @embedFile("ala2.dcd");
pub const ala2_nc = @embedFile("ala2.nc");
/// B-DNA dodecamer (1BNA, 486 atoms, 24 nucleotides): nucleic acid cartoon / base ladders.
pub const bna_pdb = @embedFile("1bna.pdb");
