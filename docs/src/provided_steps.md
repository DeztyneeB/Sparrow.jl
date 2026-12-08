# Provided Workflow Steps

Sparrow.jl includes several pre-built workflow steps that handle common radar data processing tasks. These steps are ready to use in your workflows and serve as examples for creating custom steps.

## Utility Steps

### PassThroughStep

**Module:** `utility.jl`

**Purpose:** Copy all files from input directory to output directory without modification.

**Use Cases:**
- Testing workflows
- Creating checkpoints in multi-step workflows
- Archiving intermediate results

**Parameters Required:** None

**Example:**
```julia
@workflow_step PassThroughStep  # Already defined, just use it

workflow = MyWorkflow(
    steps = [
        ("copy_raw", PassThroughStep, "base_data", true),
        # ... other steps
    ],
    # ... other params
)

# No custom implementation needed - step is already defined
```

**Behavior:**
- Copies all files from input directory to output directory
- Follows symlinks
- Processes all files regardless of time window
- Useful for creating a snapshot of data at a particular workflow stage

---

### filterByTimeStep

**Module:** `utility.jl`

**Purpose:** Filter and copy only files that fall within the specified time window.

**Use Cases:**
- Filtering data by time before expensive processing
- Selecting specific time ranges from a larger dataset
- Time-based quality control

**Parameters Required:** None (uses `start_time` and `stop_time` from workflow)

**Example:**
```julia
@workflow_step filterByTimeStep  # Already defined

workflow = MyWorkflow(
    steps = [
        ("filter", filterByTimeStep, "base_data", false),
        ("process", MyProcessingStep, "filter", true),
    ],
    # ... other params
)
```

**Behavior:**
- Parses filename to extract scan start time
- Only copies files where `start_time <= scan_start < stop_time`
- Supports CfRadial, Sigmet, and RAW file naming conventions

---

## Quality Control Steps

### RadxConvertStep

**Module:** `qc.jl`

**Purpose:** Convert radar data files to CfRadial format using RadxConvert.

**Use Cases:**
- Converting from Sigmet, UF, or other formats to CfRadial
- Standardizing data format across different radar systems
- Preparing data for downstream processing

**Parameters Required:**
- `process_all` (optional): If `true`, process all files regardless of time window

**External Dependencies:**
- `RadxConvert` command-line tool (from LROSE toolkit)

**Example:**
```julia
@workflow_step RadxConvertStep  # Already defined

workflow = MyWorkflow(
    steps = [
        ("convert", RadxConvertStep, "base_data", false),
        ("qc", MyQCStep, "convert", true),
    ],
    process_all = false,  # Only process files in time window
    # ... other params
)
```

**Behavior:**
- Runs `RadxConvert -sort_rays_by_time -const_ngates` on each input file
- Sorts rays by time for consistent ordering
- Forces constant number of gates for uniform dimensions
- Skips files outside time window (unless `process_all = true`)
- Handles multiple file formats automatically

**Output:**
- CfRadial NetCDF files with standardized structure

---

### RoninQCStep

**Module:** `qc.jl`

**Purpose:** Apply machine learning-based quality control using Ronin.jl.

**Use Cases:**
- Automated clutter removal
- Artifact detection and removal
- ML-based quality control filtering

**Parameters Required:**
- `ronin_config`: Path to Ronin configuration file (JLD2 format)

**Optional Parameters (NOAA P-3 tail radar):**
- `apply_p3_dbz_offset`: Set to `true` to apply the P-3 near-range reflectivity offset before QC (default `false`). Use it with Ronin models trained on corrected data.
- `aircraft`: `"P3"` to identify N42 or N43 from each file name, or `"N42"` / `"N43"` to set it for every file. Required when the offset is on; other aircraft are skipped with a warning.
- `p3_dbz_offset_inner_km`: Range within which the offset applies (default 5.6)
- `p3_dbz_offset_by_aircraft`: Offset in dB for each aircraft (default `Dict("N42" => 9.0, "N43" => 5.0)`)

**External Dependencies:**
- Ronin.jl package and trained models

**Example:**
```julia
@workflow_step RoninQCStep  # Already defined

workflow = MyWorkflow(
    steps = [
        ("convert", RadxConvertStep, "base_data", false),
        ("ronin_qc", RoninQCStep, "convert", true),
    ],
    ronin_config = "/path/to/ronin_config.jld2",
    # ... other params
)
```

**Behavior:**
- Loads Ronin configuration and trained models
- Copies input file to output directory
- Applies the P-3 reflectivity offset to the copy, if enabled. The corrected `DBZ` is kept in the output, so later steps use it
- Applies composite QC to the file in-place
- Modifies radar moments based on ML predictions

**Output:**
- Quality-controlled CfRadial files with artifacts removed

---

## Gridding Steps

All gridding steps use the Daisho.jl package for radar coordinate transformations and interpolation.

### Configuration via Daisho TOML

Grid geometry, the fields to grid, interpolation methods, and gridding weights are all configured in a Daisho TOML file referenced by the `daisho_config` workflow parameter:

```julia
workflow = MyWorkflow(
    steps = [
        ("grid_volume", GridVolumeStep, "qc", true),
    ],
    daisho_config = "/path/to/daisho.toml",
)
```

Generate a template with `using Daisho; print_config("daisho.toml")` and edit it for your radar. The relevant sections are:

- `[fields]` — the moments to grid, their interpolation type (`linear_interp`, `weighted_interp`, `nearest_interp`), and the special tags `define_detection` (field whose presence proves a detectable echo) and `define_scanned` (field whose presence proves the gate was scanned)
- `[io]` — fill value and undetect value for the output files
- `[gridding]` — power threshold and region-of-influence weighting options
- `[grid.cartesian]` — x/y/z extents used by volume, composite, PPI, and QVP grids
- `[grid.rhi]` — range/height extents for RHI grids
- `[grid.latlon]` — lat/lon extents for geographic grids
- `[grid.metadata]` — CF global attributes written to every gridded output

The TOML is validated when the workflow starts, and a grid step that needs a missing section raises an error naming the operation and the section. Legacy per-workflow grid parameters from older versions (`vol_xmin`, `beam_inflation`, `qc_moment_dict`, `grid_type_dict`, `missing_key`, `valid_key`, power thresholds, etc.) are ignored with a warning.

Output files are named by the scan start time with second precision, so scans within the same minute do not overwrite each other.

---

### GridRHIStep

**Module:** `grid.jl`

**Purpose:** Grid RHI (Range-Height Indicator) scans to a regular range-height grid. Each sweep in a file is gridded as a separate product.

**Use Cases:**
- Processing vertically-pointing or RHI scans
- Creating cross-sections
- Studying vertical structure

**Parameters Required:**
- `daisho_config` with `[grid.rhi]` configured

**Output:**
- Files named: `gridded_rhi_YYYYMMDD_hhmmss_AA.A.nc` (AA.A = fixed angle)
- Regular 2D grid in range and height coordinates

---

### GridCompositeStep

**Module:** `grid.jl`

**Purpose:** Create a composite (CAPPI-like) grid from volumetric radar scans.

**Use Cases:**
- Creating plan-view displays
- Analyzing horizontal structure
- Maximum/composite reflectivity products

**Parameters Required:**
- `daisho_config` with `[grid.cartesian]` configured (the z-axis settings are ignored)

**Output:**
- Files named: `gridded_composite_YYYYMMDD_hhmmss.nc`
- 2D horizontal composite grid

---

### GridVolumeStep

**Module:** `grid.jl`

**Purpose:** Grid volumetric radar data to a 3D Cartesian grid.

**Use Cases:**
- Creating 3D analysis-ready datasets
- Volume rendering
- 3D structure analysis

**Parameters Required:**
- `daisho_config` with `[grid.cartesian]` configured

**Output:**
- Files named: `gridded_volume_YYYYMMDD_hhmmss.nc`
- 3D Cartesian grid (X, Y, Z)

---

### GridLatlonStep

**Module:** `grid.jl`

**Purpose:** Grid volumetric radar data to a geographic (lat/lon) coordinate system.

**Use Cases:**
- Overlaying radar data on maps
- Multi-radar merging in geographic coordinates
- GIS integration

**Parameters Required:**
- `daisho_config` with `[grid.latlon]` configured

**Output:**
- Files named: `gridded_latlon_YYYYMMDD_hhmmss.nc`
- 3D grid in latitude, longitude, height coordinates

---

### GridPPIStep

**Module:** `grid.jl`

**Purpose:** Grid individual PPI (Plan Position Indicator) sweeps separately.

**Use Cases:**
- Analyzing individual elevation angles
- Creating elevation-specific products
- Studying elevation-dependent phenomena

**Parameters Required:**
- `daisho_config` with `[grid.cartesian]` configured (the z-axis settings are ignored)
- `max_ppi_angle`: Maximum elevation angle to grid (degrees)

**Example:**
```julia
workflow = MyWorkflow(
    steps = [
        ("grid_ppi", GridPPIStep, "qc", true),
    ],
    daisho_config = "/path/to/daisho.toml",
    max_ppi_angle = 10.0,  # Only grid sweeps <= 10 degrees
)
```

**Output:**
- Files named: `gridded_ppi_YYYYMMDD_hhmmss_EE.E.nc` (EE.E = elevation angle)
- One file per PPI sweep
- 2D horizontal grids

**Sweep selection:** Only sweeps whose `fixed_angle` is an elevation are
considered. The elevation-scanning CfRadial modes (`rhi`, `manual_rhi`,
`sunscan_rhi`, `elevation_surveillance`) store the sweep azimuth in
`fixed_angle`, and `coplane` stores the coplane rotation angle; all are skipped
with a warning, even when they appear inside a volume whose filename does not
contain "RHI". A sweep with a missing `fixed_angle` (`NaN`) is likewise skipped
with a warning rather than silently failing the threshold comparison.

---

### GridQVPStep

**Module:** `grid.jl`

**Purpose:** Generate Quasi-Vertical Profile (QVP) by averaging near-vertical scans.

**Use Cases:**
- Profiling atmospheric structure
- Time-height displays
- Microphysical retrievals

**Parameters Required:**
- `daisho_config` with `[grid.cartesian]` configured (the z-axis settings define the column)
- `min_qvp_angle`: Minimum elevation angle for QVP (degrees, typically 70-90°)

**Example:**
```julia
workflow = MyWorkflow(
    steps = [
        ("grid_qvp", GridQVPStep, "qc", true),
    ],
    daisho_config = "/path/to/daisho.toml",
    min_qvp_angle = 75.0,  # Only use scans >= 75 degrees
)
```

**Output:**
- Files named: `gridded_qvp_YYYYMMDD_hhmmss_EE.E.nc`
- Vertical profiles averaged azimuthally
- Useful for precipitation microphysics studies

**Sweep selection:** Same rules as `GridPPIStep` — sweeps whose `fixed_angle` is
not an elevation, and sweeps with a missing `fixed_angle`, are skipped with a
warning instead of being compared against `min_qvp_angle`. The angle in the output filename is always the
`fixed_angle` that passed the threshold, so a filename below `min_qvp_angle`
means that run used a different `min_qvp_angle`, or the file is left over from
an earlier run (archived products are never overwritten without
`--force_reprocess`).

---

## Derived Product Steps

### HybridScanStep

**Module:** `hybrid.jl`

**Purpose:** Collapse a time chunk's gridded PPI tilts into a single near-surface 2D
product — the "hybrid scan". Starts from the base (lowest) tilt and, wherever that
tilt has no measurement, looks upward through the higher tilts and takes the first
one whose beam is still near the surface at that cell.

**Use Cases:**
- Surface rain-rate and reflectivity products from a volume scan
- Filling low-tilt beam blockage or near/far-range gaps with the next-best look
- Any product that wants "the lowest useful measurement" rather than one fixed tilt

**Parameters Required:**
- `daisho_config` with an enabled `[hybrid_scan]` block. All of the science
  configuration lives there: which fields to carry, the base tilt (`base_angle`), the
  upper limit on fill height (`beam_height_maximum`), and whether clear air counts as
  an answer or the search climbs past it looking for echo (`require_detection`). See
  the Daisho documentation.
- `input_directory` must be a preceding PPI grid step. Steps run in declaration order
  within a chunk, so that step's grids are already on disk; every file in the
  directory is treated as one tilt of the same volume.

Each tilt's elevation angle comes from the `fixed_angle` variable Daisho writes into
gridded PPI files. For archives written before that existed, set
`[hybrid_scan] angle_pattern` to a regex with one capture group matching the angle in
the filename.

**Example:**
```julia
workflow = MyWorkflow(
    steps = [
        ("ppi",    GridPPIStep,    "qc",  true),
        ("hybrid", HybridScanStep, "ppi", true),
        # The output is a gridded PPI, so the standard plotter renders it
        ("plot_hybrid", PlotDBZRainrateStep, "hybrid", false),
    ],
    daisho_config = "/path/to/daisho.toml",
)
```

**Output:**
- One file per chunk, named `gridded_hybrid_YYYYMMDD_hhmmss.nc`
- Same layout as a gridded PPI, so `Daisho.read_gridded_ppi` and the plot steps read
  it back unchanged
- Carries the configured fields plus `elevation_angle`, recording which tilt supplied
  each cell (the `[io]` fill value where no tilt did)

**Notes:**
- A chunk with no PPI files, or a disabled `[hybrid_scan]` block, is a no-op rather
  than an error.
- The step is a thin wrapper over `Daisho.build_hybrid_scan`, which can also be
  called directly to reprocess an existing archive of gridded PPIs.

---

## Helper Functions

### get_scan_start

**Module:** `utility.jl`

**Purpose:** Read the scan start time from a radar data file's contents, not its
filename.

**How it works:**
1. Runs `RadxPrint -meta_only` on the file (any format LROSE's Radx library can
   read: CfRadial-1, Sigmet, DORADE, UF, and 30+ others) and parses the reported
   `startTimeSecs`. Requires `RadxPrint` on `PATH`.
2. Falls back to the CfRadial `time_coverage_start` global attribute, read
   directly via NCDatasets, for formats where `RadxPrint` runs but leaves the
   start time unset (notably CfRadial 2.0 / `cfrad2.*` files).
3. If neither works, logs a warning and returns `DateTime(1970, 1, 1)` so
   callers' time-window filters skip the file rather than erroring.

The filename itself is not parsed by this function; filename-based time
parsing is handled separately by the internal `_parse_filename_time`.

**Usage:**
```julia
scan_time = get_scan_start("/path/to/cfrad.20240101_120000.nc")
# Returns: DateTime(2024, 1, 1, 12, 0, 0)
```

**Note:** Requires the `RadxPrint` command-line tool (from LROSE) on `PATH`.

---

## Complete Workflow Example

Here's a complete workflow using several provided steps:

```julia
using Sparrow

@workflow_type RadarProcessingWorkflow

workflow = RadarProcessingWorkflow(
    # Directories
    base_working_dir = "/tmp/radar_processing",
    base_archive_dir = "/data/archive",
    base_data_dir = "/data/raw/radar",
    base_plot_dir = "/data/plots",
    
    # Time parameters: seconds, or a string with a unit code ("20S", "5M", "10H", "1D")
    span_seconds = "10M",
    reverse = false,
    
    # Workflow steps
    steps = [
        ("convert", RadxConvertStep, "base_data", false),
        ("ronin_qc", RoninQCStep, "convert", false),
        ("grid_volume", GridVolumeStep, "ronin_qc", true),
        ("grid_ppi", GridPPIStep, "ronin_qc", true),
    ],
    
    # Ronin QC
    ronin_config = "/data/models/ronin_seapol.jld2",
    
    # Daisho TOML with [fields], [io], [gridding], and [grid.cartesian] configured
    daisho_config = "/data/config/daisho.toml",
    
    # PPI sweep selection
    max_ppi_angle = 5.0,
    
    message_level = 2
)
```

Run with:
```bash
sparrow radar_processing.jl --datetime 20240115_120000 --num_workers 4
```

---

## Tips for Using Provided Steps

1. **Check Parameters**: Each step expects specific workflow parameters. Missing parameters will cause errors.

2. **Archive Strategy**: Set the `archive` flag (`true`/`false`) appropriately:
   - `false` for intermediate steps that can be regenerated
   - `true` for final products you want to keep

3. **Input Chaining**: Each step's input directory should match a previous step's name or "base_data":
   ```julia
   ("step1", Step1Type, "base_data", false),
   ("step2", Step2Type, "step1", false),      # Uses step1's output
   ("step3", Step3Type, "step2", true),       # Uses step2's output
   ```

4. **External Tools**: Steps using `RadxConvert` or `RadxPrint` require LROSE toolkit installed and in PATH.

5. **Performance**: Gridding steps are computationally intensive. Use multiple workers for large datasets.

6. **Customize**: These steps serve as templates. Copy and modify them for your specific needs.

---

## See Also

- [Workflow Guide](workflow_guide.md) - How to create custom workflow steps
- [Examples](examples.md) - Complete workflow examples
- [API Reference](api.md) - Core Sparrow functions