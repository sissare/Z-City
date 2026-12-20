--[[==========================================================================
    Z-City / Homigrad Toxicology — Handheld Antidote Autoinjector SWEP
    File: lua/weapons/weapon_hg_antidote.lua
    Description:
        Integrates natively with Z-City's `weapon_bandage_sh` medicine base
        (LMB self-inject, RMB inject into teammate or unconscious ragdoll,
        works while ragdolled via `WorkWithFake = true`). Automatically falls
        back to standard `weapon_base` if run outside Z-City.
==========================================================================]]--

if SERVER then AddCSLuaFile() end

local hasZCityBase = file.Exists("weapons/weapon_bandage_sh.lua", "LUA")

SWEP.Base               = hasZCityBase and "weapon_bandage_sh" or "weapon_base"
SWEP.PrintName          = "Antidote Injector"
SWEP.Instructions       = "Broad-spectrum neurotoxin & venom antidote (reduces ToxinLevel by 60-100% over 10s). LMB: self-inject. RMB: inject someone else."
SWEP.Category           = "ZCity Medicine"
SWEP.Spawnable          = true
SWEP.AdminOnly          = false

SWEP.Primary.ClipSize       = -1
SWEP.Primary.DefaultClip    = -1
SWEP.Primary.Automatic      = false
SWEP.Primary.Ammo           = "none"
SWEP.Primary.Wait           = 1
SWEP.Primary.Next           = 0

SWEP.Secondary.ClipSize     = -1
SWEP.Secondary.DefaultClip  = -1
SWEP.Secondary.Automatic    = false
SWEP.Secondary.Ammo         = "none"

SWEP.HoldType           = "normal"
SWEP.ViewModel          = hasZCityBase and "" or "models/weapons/c_medkit.mdl"
SWEP.WorldModel         = file.Exists("models/weapons/tfa_ins2/upgrades/phy_optic_eotech.mdl", "GAME")
    and "models/weapons/tfa_ins2/upgrades/phy_optic_eotech.mdl"
    or "models/healthvial.mdl"
SWEP.Model              = (Toxicology and Toxicology.SelectModel and Toxicology.SelectModel({
    "models/weapons/w_models/w_jyringe_proj.mdl",
    "models/bloocobalt/l4d/items/w_eq_adrenaline.mdl",
    "models/healthvial.mdl",
})) or "models/healthvial.mdl"
SWEP.UseHands           = true

SWEP.AutoSwitchTo       = false
SWEP.AutoSwitchFrom     = false
SWEP.Slot               = 3
SWEP.SlotPos            = 2
SWEP.WorkWithFake       = true
SWEP.offsetVec          = Vector(5, -1.5, -2.5)
SWEP.offsetAng          = Angle(90, 0, -90)
SWEP.modeNames          = { [1] = "antidote" }
SWEP.modeValuesdef      = { [1] = 1 }
SWEP.DeploySnd          = ""
SWEP.HolsterSnd         = ""
SWEP.showstats          = false

if CLIENT and file.Exists("materials/vgui/icons/ico_nalaxone.png", "GAME") then
    SWEP.WepSelectIcon   = Material("vgui/icons/ico_nalaxone.png")
    SWEP.IconOverride    = "vgui/icons/ico_nalaxone.png"
    SWEP.BounceWeaponIcon = false
end

if hasZCityBase then
    local hg_healanims = ConVarExists("hg_healanims") and GetConVar("hg_healanims")
        or CreateConVar("hg_healanims", 0, FCVAR_REPLICATED + FCVAR_ARCHIVE, "Toggle heal/food animations", 0, 1)

    function SWEP:InitializeAdd()
        self:SetHold(self.HoldType)
        self.modeValues = { [1] = 1 }
    end

    function SWEP:Think()
        local owner = self:GetOwner()
        if IsValid(owner) and not owner:KeyDown(IN_ATTACK) and hg_healanims:GetBool() then
            self:SetHolding(math.max(self:GetHolding() - 4, 0))
        end
    end

    function SWEP:Animation()
        local hold = self:GetHolding()
        self:BoneSet("r_upperarm", vector_origin, Angle(0, -hold + (100 * (hold / 100)), 0))
        self:BoneSet("r_forearm", vector_origin, Angle(-hold / 6, -hold * 2, -15))
    end

    function SWEP:DrawWorldModel()
        self.model = IsValid(self.model) and self.model or ClientsideModel(self.Model)
        local wm = self.model
        if not IsValid(wm) then return end
        local owner = self:GetOwner()
        wm:SetNoDraw(true)
        wm:SetColor(Color(150, 255, 175))
        wm:SetModelScale(self.ModelScale or 1)
        if IsValid(owner) then
            local boneName = ((owner.organism and owner.organism.rarmamputated) or (owner.zmanipstart ~= nil and owner.zmanipseq == "interact" and not (owner.organism and owner.organism.larmamputated)))
                and "ValveBiped.Bip01_L_Hand" or "ValveBiped.Bip01_R_Hand"
            local boneid = owner:LookupBone(boneName)
            if not boneid then return end
            local matrix = owner:GetBoneMatrix(boneid)
            if not matrix then return end
            local newPos, newAng = LocalToWorld(self.offsetVec, self.offsetAng, matrix:GetTranslation(), matrix:GetAngles())
            wm:SetPos(newPos)
            wm:SetAngles(newAng)
            wm:SetupBones()
        else
            wm:SetPos(self:GetPos())
            wm:SetAngles(self:GetAngles())
        end
        wm:DrawModel()
    end

    if SERVER then
        function SWEP:Heal(ent)
            if not IsValid(ent) then return end
            local owner = self:GetOwner()
            if not IsValid(owner) then return end

            if istable(hg) and isfunction(hg.GetCurrentCharacter) and ent == hg.GetCurrentCharacter(owner) and hg_healanims:GetBool() then
                self:SetHolding(math.min(self:GetHolding() + 4, 100))
                if self:GetHolding() < 100 then return end
            end

            local targetPly = ent:IsPlayer() and ent or (istable(hg) and isfunction(hg.RagdollOwner) and hg.RagdollOwner(ent))
            if not IsValid(targetPly) then return end

            local snd = (Toxicology and Toxicology.PickSound and Toxicology.PickSound({ "snd_jack_hmcd_needleprick.wav" }, { "items/medshot4.wav" })) or "items/medshot4.wav"
            local entOwner = IsValid(owner.FakeRagdoll) and owner.FakeRagdoll or owner
            entOwner:EmitSound(snd, 65, math.random(95, 105))

            if self.poisoned2 and targetPly.organism then
                targetPly.organism.poison4 = CurTime()
                self.poisoned2 = nil
            elseif (self.ToxicologyContaminatedDose or 0) > 0 and Toxicology then
                Toxicology.AddToxin(targetPly, self.ToxicologyContaminatedDose, "neurotoxin", self.ToxicologyContaminator)
            elseif Toxicology and Toxicology.ApplyAntidote then
                Toxicology.ApplyAntidote(targetPly)
            end

            self.modeValues[1] = 0
            if owner:HasWeapon("weapon_hands_sh") then
                owner:SelectWeapon("weapon_hands_sh")
            end
            self:Remove()
        end
    end
else
    -- Standalone Sandbox SWEP Fallback
    function SWEP:Initialize()
        self:SetHoldType("slam")
    end

    function SWEP:PrimaryAttack()
        if not SERVER then return end
        local owner = self:GetOwner()
        if not IsValid(owner) or not Toxicology then return end
        owner:EmitSound("items/medshot4.wav", 68, 100)
        Toxicology.ApplyAntidote(owner)
        self:Remove()
    end

    function SWEP:SecondaryAttack()
        if not SERVER then return end
        local owner = self:GetOwner()
        if not IsValid(owner) or not Toxicology then return end
        local tr = util.TraceLine({
            start = owner:EyePos(),
            endpos = owner:EyePos() + owner:GetAimVector() * 85,
            filter = owner,
        })
        if IsValid(tr.Entity) and tr.Entity:IsPlayer() and tr.Entity:Alive() then
            tr.Entity:EmitSound("items/medshot4.wav", 68, 100)
            Toxicology.ApplyAntidote(tr.Entity)
            self:Remove()
        end
    end
end
