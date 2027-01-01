# Blender 4.2+ background conversion. No third-party Python dependencies.
import sys, math
from pathlib import Path
import bpy, bmesh
from mathutils import Matrix

def main():
    src, output, obj, stl, axis, dimension = sys.argv[sys.argv.index("--")+1:]
    output = Path(output)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    result = bpy.ops.wm.usd_import(filepath=src)
    if "FINISHED" not in result:
        raise RuntimeError("USD import failed")
    meshes = [o for o in bpy.context.scene.objects if o.type == "MESH" and len(o.data.vertices)]
    if not meshes:
        raise RuntimeError("No mesh found in USDZ")
    bpy.context.view_layer.update()
    # Apply whole scene world transforms to independent mesh copies.
    matrices = {o.name: o.matrix_world.copy() for o in meshes}
    for o in meshes:
        m = matrices[o.name]
        o.data = o.data.copy()
        o.parent = None
        o.matrix_world = Matrix.Identity(4)
        o.data.transform(m)
    bpy.context.view_layer.update()
    points = (v.co for o in meshes for v in o.data.vertices)
    lo, hi = [float("inf")]*3, [-float("inf")]*3
    for v in points:
        for i in range(3):
            lo[i] = min(lo[i], v[i]); hi[i] = max(hi[i], v[i])
    bounds = [hi[i]-lo[i] for i in range(3)]
    if dimension:
        target = float(dimension)
        width = bounds["XYZ".index(axis)]
        if not math.isfinite(target) or target <= 0 or width <= 0:
            raise ValueError("Invalid dimension or empty selected axis")
        scale = target / 1000.0 / width
        for o in meshes:
            o.data.transform(Matrix.Scale(scale, 4))
        bounds = [v*scale for v in bounds]
    bpy.ops.object.select_all(action="DESELECT")
    for o in meshes:
        o.select_set(True)
    bpy.context.view_layer.objects.active = meshes[0]
    vertices = faces = boundary = nonmanifold = 0
    for o in meshes:
        bm = bmesh.new()
        try:
            bm.from_mesh(o.data)
            vertices += len(bm.verts)
            faces += len(bm.faces)
            boundary += sum(e.is_boundary for e in bm.edges)
            nonmanifold += sum(not e.is_manifold for e in bm.edges)
        finally:
            bm.free()
    if obj == "1":
        status = bpy.ops.wm.obj_export(filepath=str(output/"model.obj"), export_selected_objects=True, export_materials=True, path_mode="COPY")
        if "FINISHED" not in status: raise RuntimeError("OBJ export failed")
    if stl == "1":
        status = bpy.ops.wm.stl_export(filepath=str(output/"model.stl"), export_selected_objects=True, global_scale=1000.0)
        if "FINISHED" not in status: raise RuntimeError("STL export failed")
    report = (
        f"Vertices: {vertices}\nFaces: {faces}\nBoundary edges: {boundary}\n"
        f"Non-manifold edges: {nonmanifold}\n"
        f"Dimensions (mesh XYZ, mm): {', '.join(f'{x*1000:.3f}' for x in bounds)}\n"
        "Boundary/non-manifold counts are topology checks, not a watertight certification.\n"
        "Self-intersections and wall thickness require separate inspection.\n"
    )
    (output/"mesh-report.txt").write_text(report, encoding="utf-8")
    print(report)
if __name__ == "__main__":
    main()
