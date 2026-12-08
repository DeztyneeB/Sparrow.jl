# QC helper functions and workflow steps

function seapol_level_one()

   # Get the sigmet data from the SEA-POL server
   sigmet_raw = temp_dir * "/sigmet_raw/" * date
   if time == "now"
       link_latest_sigmet_data(date, sigmet_raw)
   else
       link_sigmet_data(date, time, sigmet_raw)
   end

   # Convert the Sigmet files to CfRadial
   msg_info("Converting Sigmet data to CfRadial...")
   sigmet_files = readdir(sigmet_raw; join=true)
   filter!(!isdir,sigmet_files)

   cfrad_raw = temp_dir * "/cfrad_raw"
   for file in sigmet_files
       scan_name = String(readchomp(pipeline(`RadxPrint -f $file`, `grep scanName`)))
       outdir = cfrad_raw
       if contains(scan_name, "VOL") || contains(scan_name, "SUR")
           outdir = outdir * "/sur"
       else
           outdir = outdir * "/rhi"
       end

       # Need to sort and force the number of gates to get time, range dimension instead of n_points
       run(`RadxConvert -sort_rays_by_time -outdir $outdir -const_ngates -f $file`)
   end
end

@workflow_step RadxConvertStep
function workflow_step(workflow::SparrowWorkflow, ::Type{RadxConvertStep}, input_dir::String, output_dir::String; start_time::DateTime, stop_time::DateTime, step_name::String, kwargs...)

    msg_info("Executing Step $(step_name) for $(typeof(workflow)) ...")

    # Convert the input files to CfRadial
    msg_info("Converting data to CfRadial...")
    input_files = readdir(input_dir; join=true)
    filter!(!isdir, input_files)
    # RadxConvert appends the YYYYMMDD itself, so hand it the parent of the
    # working step directory (`temp_dir/<step>/YYYYMMDD`). The working tree is
    # always date-organized regardless of the archive/plot `date_subdir` setting.
    radx_output_dir = dirname(output_dir)
    for file in input_files
        scan_start = get_scan_start(file)
        if scan_start < start_time || scan_start >= stop_time
            msg_debug("Skipping $file")
            continue
        end
        try
            run(`RadxConvert -sort_rays_by_time -outdir $radx_output_dir -const_ngates -f $file`)
        catch e
            msg_warning("Error converting $file with RadxConvert: $e")
            continue
        end
    end
end

# Per-worker cache for Ronin config + loaded models. Workers stay alive for the
# whole run, so the cache amortizes the JLD2 load (≈45s per call) across every
# chunk that worker handles. Keyed by absolute config path so two workflows
# pointing at different configs don't share an entry.
const RONIN_CACHE = Dict{String,NamedTuple}()

function _get_ronin_resources(config_path::String)
    key = abspath(config_path)
    cached = get(RONIN_CACHE, key, nothing)
    cached === nothing || return cached
    msg_info("Loading Ronin config, models, and metadata from $config_path (one-time per worker)...")
    config = load_config(config_path)
    # One JLD2 read per model that yields both the model and metadata.
    metadata = [Ronin.load_model_with_metadata(p, config.task_mode)
                for p in config.model_output_paths]
    models = Ronin.DecisionTree.RandomForestClassifier[md.model for md in metadata]
    cached = (config=config, models=models, metadata=metadata)
    RONIN_CACHE[key] = cached
    return cached
end

"""
    apply_p3_offset_if_needed!(workflow::SparrowWorkflow, files) → Nothing

Apply the NOAA P-3 near-range reflectivity offset to `files` in place when the
workflow asks for it, so Ronin sees the same corrected `DBZ` its P-3 models were
trained on. Does nothing unless `apply_p3_dbz_offset = true`.

# Workflow Parameters
- `apply_p3_dbz_offset`: Turn the correction on (default `false`)
- `aircraft`: `"P3"` to identify N42 or N43 from each file's name, or a tail number
  (`"N42"`, `"N43"`) to use for every file. Required when the correction is on. Any
  other aircraft (e.g. `"GIV"`) is skipped with a warning.
- `p3_dbz_offset_inner_km`: Apply the offset within this range (default from Ronin)
- `p3_dbz_offset_by_aircraft`: Offset in dB for each tail number (default from Ronin)
"""
function apply_p3_offset_if_needed!(workflow::SparrowWorkflow, files)
    get_param(workflow, "apply_p3_dbz_offset", false) || return nothing

    aircraft = uppercase(string(get_param(workflow, "aircraft", "")))
    if isempty(aircraft)
        msg_error("`apply_p3_dbz_offset = true` requires the `aircraft` workflow parameter: " *
                  "\"P3\" to identify N42 or N43 from each file name, or \"N42\" / \"N43\".")
    elseif aircraft in ("P3", "P-3")
        # Only the file name: Ronin searches the whole string it is given, and a
        # directory name could match the wrong aircraft. Identify every file before
        # changing any of them.
        tail_numbers = [Ronin.infer_p3_aircraft(basename(file)) for file in files]
    elseif aircraft in ("N42", "NOAA42", "N43", "NOAA43")
        tail_numbers = fill(aircraft, length(files))
    else
        msg_warning("Aircraft $aircraft is not a P-3; skipping the P-3 DBZ offset")
        return nothing
    end

    msg_info("Applying P-3 DBZ offset before Ronin QC...")
    inner_km = get_param(workflow, "p3_dbz_offset_inner_km", Ronin.P3_DBZ_INNER_KM)
    offsets = get_param(workflow, "p3_dbz_offset_by_aircraft", Ronin.DEFAULT_P3_DBZ_OFFSETS)
    for (file, tail_number) in zip(files, tail_numbers)
        Ronin.apply_p3_dbz_offset!(file; aircraft=tail_number, inner_km=inner_km, offsets=offsets)
    end
    return nothing
end

@workflow_step RoninQCStep
function workflow_step(workflow::SparrowWorkflow, ::Type{RoninQCStep}, input_dir::String, output_dir::String; start_time::DateTime, stop_time::DateTime, step_name::String, kwargs...)

    msg_info("Executing Step $(step_name) for $(typeof(workflow)) ...")

    msg_info("Processing with Ronin...")
    input_files = filter(!isdir, readdir(input_dir; join=true))
    filter!(input_files) do file
        scan_start = get_scan_start(file)
        scan_start >= start_time && scan_start < stop_time
    end
    if length(input_files) > 0
        output_files = [replace(f, input_dir => output_dir) for f in input_files]
        for (src, dst) in zip(input_files, output_files)
            cp(src, dst; follow_symlinks=true)
        end
        apply_p3_offset_if_needed!(workflow, output_files)
        cached = _get_ronin_resources(workflow["ronin_config"])
        composite_QC(cached.config, output_files, cached.models, cached.metadata)
    end
end
