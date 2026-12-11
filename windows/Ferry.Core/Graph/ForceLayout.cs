using System.Numerics;

namespace Ferry.Core;

/// <summary>Układ 3D „na siłach” (jak ForceLayout.swift): kulki się odpychają, połączenia działają jak sprężyny.
/// Węzeł 0 (ten komputer) stoi w środku. Przy zmianie grafu znane kulki zostają na miejscu, nowe pojawiają się przy rodzicu.</summary>
public sealed class ForceLayout
{
    private List<string> _ids = [];
    private Vector3[] _positions = [];
    private Vector3[] _velocities = [];
    private IReadOnlyList<GraphLink> _links = [];
    private float[] _weights = [];
    private readonly Random _random = new();

    public IReadOnlyList<string> Ids => _ids;
    public Vector3[] Positions => _positions;
    /// <summary>„Temperatura”: maleje z każdym krokiem; poniżej <see cref="RestAlpha"/> układ stoi.</summary>
    public float Alpha { get; private set; } = 1;
    public const float RestAlpha = 0.015f;
    public bool IsMoving => Alpha > RestAlpha;

    public void Update(NetworkGraph graph)
    {
        var old = new Dictionary<string, (Vector3 P, Vector3 V)>();
        for (int i = 0; i < _ids.Count; i++) old.TryAdd(_ids[i], (_positions[i], _velocities[i]));
        var positions = new Vector3[graph.Nodes.Count];
        var velocities = new Vector3[graph.Nodes.Count];
        int added = 0;
        for (int index = 0; index < graph.Nodes.Count; index++)
        {
            var node = graph.Nodes[index];
            if (old.TryGetValue(node.Id, out var known))
            {
                positions[index] = known.P;
                velocities[index] = known.V;
            }
            else
            {
                added++;
                var start = graph.Parent(index) is { } parent ? positions[parent] : Vector3.Zero;
                float spread = index == 0 ? 0 : node.IsFile ? 6 : 25;
                positions[index] = start + RandomUnit() * spread;
            }
        }
        var oldCount = _ids.Count;
        _ids = graph.Nodes.Select(n => n.Id).ToList();
        _positions = positions;
        _velocities = velocities;
        _links = graph.Links;
        // Pliki są lekkie — odpychają słabiej (gęste chmurki przy urządzeniach), komputery mocno.
        _weights = graph.Nodes.Select(n => n.IsFile ? 0.35f : 1f).ToArray();
        if (added > 0 || oldCount != _ids.Count) Alpha = Math.Max(Alpha, added > 3 ? 1 : 0.5f);
    }

    /// <summary>Jeden krok symulacji. Zwraca true, jeśli coś się poruszyło.</summary>
    public bool Step()
    {
        int count = _positions.Length;
        if (count <= 1 || !IsMoving) return false;
        var force = new Vector3[count];
        // Odpychanie (każdy z każdym; przy kilkuset kulkach to ułamek milisekundy).
        const float strength = 260;
        for (int i = 0; i < count; i++)
        {
            var pi = _positions[i];
            for (int j = i + 1; j < count; j++)
            {
                var delta = pi - _positions[j];
                var distance2 = delta.LengthSquared();
                if (distance2 < 0.01f)
                {
                    delta = RandomUnit() * 0.1f;
                    distance2 = 0.01f;
                }
                if (distance2 >= 40_000) continue;
                var push = delta * (strength * _weights[i] * _weights[j] / (distance2 * MathF.Sqrt(distance2)));
                force[i] += push;
                force[j] -= push;
            }
        }
        // Sprężyny połączeń.
        foreach (var link in _links)
        {
            var delta = _positions[link.B] - _positions[link.A];
            var distance = Math.Max(delta.Length(), 0.01f);
            var pull = delta * ((distance - link.Length) / distance * 0.08f);
            force[link.A] += pull * _weights[link.B];
            force[link.B] -= pull * _weights[link.A];
        }
        for (int i = 1; i < count; i++)
        {
            force[i] -= _positions[i] * 0.002f; // lekki powrót do środka (odłączone kulki nie odlatują)
            _velocities[i] = (_velocities[i] + force[i] * Alpha) * 0.6f;
            var speed = _velocities[i].Length();
            if (speed > 8) _velocities[i] *= 8 / speed;
            _positions[i] += _velocities[i];
        }
        _positions[0] = Vector3.Zero;
        Alpha *= 0.985f;
        return true;
    }

    /// <summary>Kilka kroków od razu (np. przed pierwszym pokazaniem, żeby nie było „wybuchu”).</summary>
    public void Settle(int steps)
    {
        for (int i = 0; i < steps && Step(); i++) { }
    }

    public Vector3? PositionOf(string id)
    {
        var i = _ids.IndexOf(id);
        return i < 0 ? null : _positions[i];
    }

    private Vector3 RandomUnit()
    {
        var v = new Vector3(_random.NextSingle() * 2 - 1, _random.NextSingle() * 2 - 1, _random.NextSingle() * 2 - 1);
        var length = v.Length();
        return length > 0.001f ? v / length : Vector3.UnitX;
    }
}
