//! Test fixtures embedded for unit tests (`@import("fixtures")`).
pub const crn_pdb = @embedFile("1crn.pdb");
pub const crn_cif = @embedFile("1crn.cif");
pub const f2b_cif = @embedFile("5f2b.cif");
pub const ethanol_sdf = @embedFile("ethanol.sdf");
pub const benzene_mol2 = @embedFile("benzene.mol2");
