# Tests for the P-3 reflectivity offset that RoninQCStep applies before Ronin QC.

using Test
using Sparrow
using Sparrow.NCDatasets
using Dates

include("generate_test_cfradial.jl")

@workflow_type P3OffsetTestWorkflow

const N42_FILE = "cfrad.20220907_125306_N42RF-TM_AIR.nc"
const N43_FILE = "cfrad.20220907_125306_N43RF-TM_AIR.nc"

# DBZ is 0 everywhere and gates run from 0.4 to 10.3 km, so any nonzero value is the offset
function _p3_file(dir, name)
    path = joinpath(mkpath(dir), name)
    generate_test_cfradial(path; start_time = DateTime(2022, 9, 7, 12, 53, 6),
                           end_time = DateTime(2022, 9, 7, 12, 53, 12), ngates = 100)
    return path
end

# The offset found within `inner_km`; fails if it is not uniform there or leaks outside
function _applied_offset(path; inner_km = 5.6)
    NCDataset(path) do ds
        dbz = ds["DBZ"][:, :]
        inner = ds["range"][:] .<= inner_km * 1000
        @test any(inner) && !all(inner)
        @test all(==(0), dbz[.!inner, :])
        @test allequal(dbz[inner, :])
        return first(dbz[inner, :])
    end
end

@testset "aircraft = \"P3\" identifies each file by its own name" begin
    mktempdir() do tmp
        # Directory names must not decide the aircraft: this path contains both tail
        # numbers, and "2tm" is a string Ronin also recognizes as N42
        dir = joinpath(tmp, "N42_N43_2022", "a2tmYz")
        files = [_p3_file(dir, N42_FILE), _p3_file(dir, N43_FILE)]
        wf = P3OffsetTestWorkflow(aircraft = "P3", apply_p3_dbz_offset = true)
        Sparrow.apply_p3_offset_if_needed!(wf, files)
        @test _applied_offset.(files) == [9, 5]

        # Already-corrected files are not corrected twice
        Sparrow.apply_p3_offset_if_needed!(wf, files)
        @test _applied_offset.(files) == [9, 5]
    end
end

@testset "a tail number applies to every file" begin
    mktempdir() do tmp
        for (aircraft, offset) in (("N42", 9), ("n43", 5), ("NOAA43", 5))
            file = _p3_file(joinpath(tmp, aircraft), "cfrad.20220907_125306_AIR.nc")
            wf = P3OffsetTestWorkflow(aircraft = aircraft, apply_p3_dbz_offset = true)
            Sparrow.apply_p3_offset_if_needed!(wf, [file])
            @test _applied_offset(file) == offset
        end
    end
end

@testset "offset and range overrides" begin
    mktempdir() do tmp
        file = _p3_file(tmp, N42_FILE)
        wf = P3OffsetTestWorkflow(aircraft = "P-3", apply_p3_dbz_offset = true,
                                  p3_dbz_offset_inner_km = 2.0,
                                  p3_dbz_offset_by_aircraft = Dict("N42" => 7.5))
        Sparrow.apply_p3_offset_if_needed!(wf, [file])
        @test _applied_offset(file; inner_km = 2.0) == 7.5
    end
end

@testset "files are left alone when the offset does not apply" begin
    mktempdir() do tmp
        file = _p3_file(tmp, N42_FILE)
        original = read(file)
        for wf in (P3OffsetTestWorkflow(),
                   P3OffsetTestWorkflow(aircraft = "P3"),
                   P3OffsetTestWorkflow(aircraft = "P3", apply_p3_dbz_offset = false),
                   P3OffsetTestWorkflow(aircraft = "GIV", apply_p3_dbz_offset = true))
            Sparrow.apply_p3_offset_if_needed!(wf, [file])
            @test read(file) == original
        end
    end
end

@testset "unset optional parameters do not log errors" begin
    output = mktemp() do path, io
        redirect_stdout(io) do
            redirect_stderr(io) do
                Sparrow.apply_p3_offset_if_needed!(P3OffsetTestWorkflow(), String[])
            end
        end
        flush(io)
        read(path, String)
    end
    @test !occursin("ERROR", output)
end

@testset "an unidentifiable aircraft is an error, and no file is modified" begin
    mktempdir() do tmp
        files = [_p3_file(tmp, N42_FILE), _p3_file(tmp, "cfrad.20220907_125306_AIR.nc")]
        original = read.(files)
        no_aircraft = P3OffsetTestWorkflow(apply_p3_dbz_offset = true)
        @test_throws "aircraft" Sparrow.apply_p3_offset_if_needed!(no_aircraft, files)
        p3 = P3OffsetTestWorkflow(aircraft = "P3", apply_p3_dbz_offset = true)
        @test_throws "Could not infer P-3 aircraft" Sparrow.apply_p3_offset_if_needed!(p3, files)
        @test read.(files) == original
    end
end

# get_scan_start needs RadxPrint to place the file in the processing window
if Sys.which("RadxPrint") !== nothing
    @testset "RoninQCStep corrects its output copy before QC" begin
        mktempdir() do tmp
            input_dir, output_dir = joinpath(tmp, "in"), mkpath(joinpath(tmp, "out"))
            input = _p3_file(input_dir, N43_FILE)
            original = read(input)
            # The missing config stops the step where QC would begin
            wf = P3OffsetTestWorkflow(aircraft = "P3", apply_p3_dbz_offset = true,
                                      ronin_config = joinpath(tmp, "missing.jld2"))
            @test_throws Exception Sparrow.workflow_step(wf, RoninQCStep, input_dir, output_dir;
                start_time = DateTime(2022, 9, 7, 12), stop_time = DateTime(2022, 9, 7, 13),
                step_name = "ronin")
            @test _applied_offset(joinpath(output_dir, N43_FILE)) == 5
            @test read(input) == original
        end
    end
else
    @testset "RoninQCStep corrects its output copy before QC" begin
        @test_skip true  # RadxPrint not available
    end
end
