import importlib.util
from pathlib import Path

import pytest

_SEED_PATH = Path(__file__).parents[1] / "e2e" / "seed" / "seed.py"
_SPEC = importlib.util.spec_from_file_location("e2e_seed", _SEED_PATH)
seed = importlib.util.module_from_spec(_SPEC)
assert _SPEC.loader is not None
_SPEC.loader.exec_module(seed)


def test_small_direct_upload_tier_contains_complete_ct_pet_studies():
    manifest = seed.read_manifest()

    picks = seed.small_tier_picks(manifest)
    modalities = {}
    for pick in picks:
        study = (pick["patient_slot"], pick["study_slot"])
        modalities.setdefault(study, set()).add(pick["modality_slot"])

    assert modalities == {
        ("patient-01", "study-01"): {"CT", "PET"},
        ("patient-02", "study-01"): {"CT", "PET"},
    }


# Seeded DICOM series must be the complete source series. Dropping slices at a
# fractional stride (69 -> 40 kept gaps of 4.25 and 8.5 mm) makes VolView warn
# that the series "does not sample one regular volume".

_ORIENTATION = [1, 0, 0, 0, 1, 0]


def _write_series(directory, positions, series_uid):
    import pydicom
    from pydicom.dataset import FileMetaDataset
    from pydicom.uid import ExplicitVRLittleEndian, generate_uid

    directory.mkdir(parents=True)
    paths = []
    # Shuffle file names against InstanceNumber so ordering is really tested.
    for number, z in reversed(list(enumerate(positions, start=1))):
        meta = FileMetaDataset()
        meta.MediaStorageSOPClassUID = "1.2.840.10008.5.1.4.1.1.2"
        meta.MediaStorageSOPInstanceUID = generate_uid()
        meta.TransferSyntaxUID = ExplicitVRLittleEndian
        ds = pydicom.Dataset()
        ds.file_meta = meta
        ds.SOPClassUID = meta.MediaStorageSOPClassUID
        ds.SOPInstanceUID = meta.MediaStorageSOPInstanceUID
        ds.SeriesInstanceUID = series_uid
        ds.Modality = "CT"
        ds.InstanceNumber = number
        ds.ImageOrientationPatient = _ORIENTATION
        ds.ImagePositionPatient = [0, 0, z]
        path = directory / f"{generate_uid()}.dcm"
        ds.save_as(path, enforce_file_format=True)
        paths.append(path)
    return paths


def _synthetic_seed(tmp_path, monkeypatch, counts):
    data = tmp_path / "data"
    developer = data / "developer"
    monkeypatch.setattr(seed, "DATA_DIR", data)
    monkeypatch.setattr(seed, "DEVELOPER_DATA_DIR", developer)
    for relative in (
        "prostate/5.seg.total-segmentator.nrrd",
        "prostate/dicom/1.dcm",
        "fetus/fetus.mha",
        "fetus/fetus.seg.nrrd",
        f"{seed.RETINAL_FOLDER_NAME}/jhu-hc01.nrrd",
        f"{seed.RETINAL_FOLDER_NAME}/jhu-hc01.seg.nrrd",
    ):
        (developer / relative).parent.mkdir(parents=True, exist_ok=True)
        (developer / relative).write_bytes(b"")

    picks, files = [], {}
    for index, (modality, count) in enumerate(counts):
        uid = f"1.2.3.{index}"
        files[uid] = _write_series(
            data / uid, [4.25 * i for i in range(count)], uid
        )
        picks.append(
            {
                "patient_slot": "patient-01",
                "study_slot": "study-01",
                "modality_slot": modality,
                "StudyInstanceUID": "1.2.3",
                "SeriesInstanceUID": uid,
                "Modality": modality,
                "instanceCount": count,
            }
        )
    return {"trial": picks, "ultrasound": []}, files


def test_staging_plan_keeps_every_instance_in_order(tmp_path, monkeypatch):
    manifest, files = _synthetic_seed(tmp_path, monkeypatch, [("CT", 69), ("PET", 69)])

    plan = seed.build_staging_plan(manifest)

    for pick in manifest["trial"]:
        prefix = f"trial/patient-01/study-01/{pick['modality_slot']}/"
        staged = [o for o in plan["objects"] if o["key"].startswith(prefix)]
        assert len(staged) == pick["instanceCount"]
        assert {o["local"] for o in staged} == {
            str(p) for p in files[pick["SeriesInstanceUID"]]
        }
        positions = seed.slice_positions([Path(o["local"]) for o in staged])
        assert seed.spacing_problem(positions) is None
        # Keys follow InstanceNumber, which here runs with z.
        import pydicom

        numbers = [int(pydicom.dcmread(o["local"]).InstanceNumber) for o in staged]
        assert numbers == sorted(numbers)


def test_an_incomplete_local_series_is_refused(tmp_path, monkeypatch):
    manifest, files = _synthetic_seed(tmp_path, monkeypatch, [("CT", 5)])
    files["1.2.3.0"][0].unlink()

    with pytest.raises(SystemExit):
        seed.series_instances(manifest["trial"][0])


def test_spacing_check_flags_a_decimated_series():
    full = [4.25 * i for i in range(69)]
    # The stride the old 40-slice subsample used.
    decimated = [full[int(i * 69 / 40)] for i in range(40)]

    assert seed.spacing_problem(full) is None
    assert seed.spacing_problem(decimated) is not None
    # Rounded scanner positions (3.27/3.29 mm) are still one regular grid.
    assert seed.spacing_problem([0, 3.27, 6.56, 9.83]) is None
    assert seed.spacing_problem([0, 1, 1, 2]) is not None


def test_small_tier_pins_complete_series_only():
    """The direct-upload tier must not depend on a per-series slice limit."""
    for pick in seed.small_tier_picks(seed.read_manifest()):
        assert pick["instanceCount"] >= seed.CT_MIN_INSTANCES
    assert not hasattr(seed, "subsample")


def _cached_trial_series():
    picks = seed.read_manifest()["trial"]
    cached = [
        p for p in picks
        if len(list(seed.series_dir(p["SeriesInstanceUID"]).glob("*.dcm")))
        == p["instanceCount"]
    ]
    return cached


@pytest.mark.parametrize(
    "pick",
    _cached_trial_series(),
    ids=lambda p: f"{p['patient_slot']}-{p['study_slot']}-{p['modality_slot']}",
)
def test_cached_pinned_series_are_evenly_spaced(pick):
    """Runs only for series in the local `seed.py fetch` cache."""
    files = seed.series_instances(pick)
    assert seed.spacing_problem(seed.slice_positions(files)) is None


def test_a_partly_downloaded_series_is_fetched_again(tmp_path, monkeypatch):
    """fetch must not skip a series that an interrupted download left short."""
    manifest, files = _synthetic_seed(tmp_path, monkeypatch, [("CT", 5)])
    pick = manifest["trial"][0]
    assert seed.series_complete(pick)

    files[pick["SeriesInstanceUID"]][0].unlink()

    assert not seed.series_complete(pick)
