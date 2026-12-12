#!/usr/bin/env nextflow
nextflow.enable.dsl = 2

/*
 * Endure Phase 2A — Workstream D: AI-from-Photos Building Model Pipeline (DSL2)
 *
 * Stages:
 *   1. EXTRACT_BUILDINGS  -> Fetch z15 planet MVT tiles & split hero buildings into per-building JSONs
 *   2. FETCH_PHOTOS       -> Parallel per building: Mapillary Graph API v4 + Wikimedia Commons geosearch
 *   3. BUILD_PHOTO_MODEL  -> Parallel per building: Vision LLM (openai|gemini|anthropic) + headless Blender loop
 *   4. COLLECT_MANIFEST   -> Aggregate baker_manifest.json + batch_summary.{json,txt}
 *
 * All scripts are baked into /usr/local/bin inside the pinned ECR container and invoked by bare name.
 * No executor 'local' is set — Seqera Platform's AWS Batch compute environment provides the executor.
 */

params.area = 'stanford-main-quad'
params.provider = null
params.model = null
params.max_iterations = 4
params.max_tris = 20000
params.min_area_m2 = 80.0
params.limit = 12
params.radius_m = 80.0
params.sources = 'mapillary,wikimedia'
params.render_engine = 'CYCLES'
params.samples = 16
params.tile_url_template = 'https://assets.endure.health/tiles/planet/{z}/{x}/{y}.mvt'
params.outdir = 's3://endure-design-outputs/photo-models'

def run_stamp = new Date().format('yyyyMMdd_HHmmss')
def run_outdir = "${params.outdir}/${run_stamp}"

process EXTRACT_BUILDINGS {
    container '799850497656.dkr.ecr.us-west-2.amazonaws.com/endure-photo-models:v1'
    cpus 2
    memory '3 GB'
    time '20m'
    publishDir "${run_outdir}/extracted", mode: 'copy'

    input:
    val area_spec

    output:
    path 'buildings/*.json', emit: building_jsons
    path 'buildings.csv', emit: buildings_csv
    path 'area_extracted.json', emit: area_json

    script:
    def limit_arg = params.limit ? "--limit ${params.limit}" : ""
    """
    run_batch.py \\
        --area "${area_spec}" \\
        --tile-url-template "${params.tile_url_template}" \\
        --min-area-m2 ${params.min_area_m2} \\
        ${limit_arg} \\
        --split-dir buildings \\
        --emit-nextflow-csv buildings.csv
    """
}

process FETCH_PHOTOS {
    container '799850497656.dkr.ecr.us-west-2.amazonaws.com/endure-photo-models:v1'
    tag "${building_id}"
    cpus 2
    memory '3 GB'
    time '20m'
    maxRetries 1
    secret 'MAPILLARY_ACCESS_TOKEN'
    publishDir "${run_outdir}/buildings/${building_id}", mode: 'copy', pattern: 'photos_sidecar.json'

    input:
    tuple val(building_id), path(building_json)

    output:
    tuple val(building_id), path(building_json), path('photos_sidecar.json'), path('photos'), emit: fetched

    script:
    """
    fetch_photos.py \\
        --building-json "${building_json}" \\
        --output-dir . \\
        --sources "${params.sources}" \\
        --max-photos 12 \\
        --radius-m ${params.radius_m}
    """
}

process BUILD_PHOTO_MODEL {
    container '799850497656.dkr.ecr.us-west-2.amazonaws.com/endure-photo-models:v1'
    tag "${building_id}"
    cpus 4
    memory '6 GB'
    time '60m'
    maxRetries 1
    errorStrategy { task.attempt <= 1 ? 'retry' : 'ignore' }
    secret 'OPENAI_API_KEY'
    secret 'GEMINI_API_KEY'
    secret 'ANTHROPIC_API_KEY'
    publishDir "${run_outdir}/buildings", mode: 'copy', pattern: "${building_id}/*"

    input:
    tuple val(building_id), path(building_json), path(sidecar_json), path(photos_dir)

    output:
    path "${building_id}.build_report.json", emit: reports
    path "${building_id}.manifest_entry.json", optional: true, emit: manifest_entries
    path "${building_id}/build_report.json", emit: published_reports
    path "${building_id}/manifest_entry.json", optional: true, emit: published_manifests
    path "${building_id}/model.glb", optional: true, emit: glbs
    path "${building_id}/turntable.png", optional: true, emit: turntables
    path "${building_id}/comparison.png", optional: true, emit: comparisons
    path "${building_id}/photos_sidecar.json", optional: true, emit: sidecars
    path "${building_id}/scene.py", optional: true, emit: scripts

    script:
    """
    # Rewrite photo local_path entries in sidecar to current staged workdir so Blender & LLM read staged files
    python3 -c '
import json, pathlib
sc_path = pathlib.Path("${sidecar_json}")
sc = json.loads(sc_path.read_text())
pdir = pathlib.Path("photos").resolve()
for p in sc.get("photos", []):
    fn = p.get("filename")
    if fn and (pdir / fn).is_file():
        p["local_path"] = str(pdir / fn)
sc_path.write_text(json.dumps(sc, indent=2) + "\\n")
'

    build_model.py \\
        --sidecar "${sidecar_json}" \\
        --building-id "${building_id}" \\
        --provider "${params.provider}" \\
        --model "${params.model}" \\
        --max-iterations ${params.max_iterations} \\
        --max-tris ${params.max_tris} \\
        --render-engine "${params.render_engine}" \\
        --samples ${params.samples} \\
        --output-dir "${building_id}" \\
        --write-failure-report

    cp "${building_id}/build_report.json" "${building_id}.build_report.json"
    if [ -f "${building_id}/manifest_entry.json" ]; then
        cp "${building_id}/manifest_entry.json" "${building_id}.manifest_entry.json"
    fi
    """
}

process COLLECT_MANIFEST {
    container '799850497656.dkr.ecr.us-west-2.amazonaws.com/endure-photo-models:v1'
    cpus 2
    memory '3 GB'
    time '20m'
    publishDir "${run_outdir}", mode: 'copy'

    input:
    path collected_files

    output:
    path 'baker_manifest.json', emit: manifest
    path 'batch_summary.json', emit: summary_json
    path 'batch_summary.txt', emit: summary_txt

    script:
    """
    mkdir -p stage_reports
    cp -f *build_report.json *manifest_entry.json stage_reports/ 2>/dev/null || true
    run_batch.py --collect-reports-dir stage_reports --output-dir .
    """
}

workflow {
    if (!params.provider || !(params.provider in ['openai', 'gemini', 'anthropic'])) {
        error "params.provider is required and must be one of: openai, gemini, anthropic (no default vendor bias)."
    }
    if (!params.model) {
        error "params.model is required (e.g., gpt-5, gemini-2.5-pro, claude-sonnet-4-6)."
    }

    log.info """
    =========================================================
    Endure Photo-Models Pipeline
    =========================================================
    area           : ${params.area}
    provider       : ${params.provider}
    model          : ${params.model}
    max_iterations : ${params.max_iterations}
    max_tris       : ${params.max_tris}
    sources        : ${params.sources}
    outdir         : ${run_outdir}
    =========================================================
    """.stripIndent()

    extracted = EXTRACT_BUILDINGS(params.area)

    building_ch = extracted.building_jsons
        .flatten()
        .map { f -> tuple(f.baseName, f) }

    photos_ch = FETCH_PHOTOS(building_ch)
    built = BUILD_PHOTO_MODEL(photos_ch.fetched)

    all_reports = built.reports
        .mix(built.manifest_entries)
        .collect()

    COLLECT_MANIFEST(all_reports)
}
